# Runs one executable from SYSTEM as the user of an interactive session, with no window,
# and returns what it printed. Used for tools that only work in the user's own session
# (VBoxManage sees only that user's virtual machines) where students cannot run a shell.
# It can also show that user a message.
#
# The C# is compiled on first use only, never at import time. C# 5 only: Windows
# PowerShell 5.1 compiles with the .NET Framework 4 csc.

function Get-OpenPathSessionProcessSource {
    return @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace OpenPath
{
    public sealed class SessionProcessResult
    {
        public bool Started;
        public bool TimedOut;
        public int ExitCode = -1;
        public byte[] Output = new byte[0];
        public string Error = string.Empty;
    }

    public static class SessionProcess
    {
        private const uint MaximumAllowed = 0x02000000;
        private const int SecurityImpersonation = 2;
        private const int TokenPrimary = 1;
        private const uint CreateNoWindow = 0x08000000;
        private const uint CreateUnicodeEnvironment = 0x00000400;
        private const uint ExtendedStartupInfoPresent = 0x00080000;
        private const int StartfUseStdHandles = 0x00000100;
        private const uint HandleFlagInherit = 0x00000001;
        private const uint GenericRead = 0x80000000;
        private const uint FileShareReadWrite = 0x00000003;
        private const uint OpenExisting = 3;
        private const uint WaitObject0 = 0;
        private const int ProcThreadAttributeHandleList = 0x00020002;
        private const int OutputLimit = 1024 * 1024;

        [StructLayout(LayoutKind.Sequential)]
        private struct SecurityAttributes
        {
            public int nLength;
            public IntPtr lpSecurityDescriptor;
            public int bInheritHandle;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct StartupInfo
        {
            public int cb;
            public string lpReserved;
            public string lpDesktop;
            public string lpTitle;
            public int dwX;
            public int dwY;
            public int dwXSize;
            public int dwYSize;
            public int dwXCountChars;
            public int dwYCountChars;
            public int dwFillAttribute;
            public int dwFlags;
            public short wShowWindow;
            public short cbReserved2;
            public IntPtr lpReserved2;
            public IntPtr hStdInput;
            public IntPtr hStdOutput;
            public IntPtr hStdError;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct StartupInfoEx
        {
            public StartupInfo StartupInfo;
            public IntPtr lpAttributeList;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ProcessInformation
        {
            public IntPtr hProcess;
            public IntPtr hThread;
            public int dwProcessId;
            public int dwThreadId;
        }

        [DllImport("wtsapi32.dll", SetLastError = true)]
        private static extern bool WTSQueryUserToken(uint sessionId, out IntPtr token);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool DuplicateTokenEx(IntPtr existingToken, uint desiredAccess, IntPtr tokenAttributes,
            int impersonationLevel, int tokenType, out IntPtr newToken);

        [DllImport("userenv.dll", SetLastError = true)]
        private static extern bool CreateEnvironmentBlock(out IntPtr environment, IntPtr token, bool inherit);

        [DllImport("userenv.dll", SetLastError = true)]
        private static extern bool DestroyEnvironmentBlock(IntPtr environment);

        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool CreateProcessAsUserW(IntPtr token, string applicationName, StringBuilder commandLine,
            IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint creationFlags,
            IntPtr environment, string currentDirectory, ref StartupInfoEx startupInfo, out ProcessInformation processInformation);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CreatePipe(out IntPtr readPipe, out IntPtr writePipe, ref SecurityAttributes attributes, int size);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetHandleInformation(IntPtr handle, uint mask, uint flags);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern IntPtr CreateFileW(string fileName, uint desiredAccess, uint shareMode,
            ref SecurityAttributes attributes, uint creationDisposition, uint flagsAndAttributes, IntPtr templateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool InitializeProcThreadAttributeList(IntPtr attributeList, int attributeCount, int flags, ref IntPtr size);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool UpdateProcThreadAttribute(IntPtr attributeList, uint flags, IntPtr attribute,
            IntPtr value, IntPtr size, IntPtr previousValue, IntPtr returnSize);

        [DllImport("kernel32.dll")]
        private static extern void DeleteProcThreadAttributeList(IntPtr attributeList);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool PeekNamedPipe(IntPtr pipe, IntPtr buffer, int bufferSize, IntPtr bytesRead,
            out int totalBytesAvailable, IntPtr bytesLeft);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool ReadFile(IntPtr file, byte[] buffer, int bytesToRead, out int bytesRead, IntPtr overlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetExitCodeProcess(IntPtr process, out int exitCode);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool TerminateProcess(IntPtr process, uint exitCode);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);

        [DllImport("wtsapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool WTSSendMessageW(IntPtr server, uint sessionId, string title, int titleBytes,
            string message, int messageBytes, uint style, int timeoutSeconds, out int response, bool wait);

        // Shows a message box in front of everything and returns at once. Empty when it was sent.
        public static string Notify(uint sessionId, string title, string message, int timeoutSeconds)
        {
            const uint iconWarning = 0x00000030;
            const uint setForeground = 0x00010000;
            const uint topMost = 0x00040000;
            int response;
            bool sent = WTSSendMessageW(IntPtr.Zero, sessionId, title, title.Length * 2, message, message.Length * 2,
                iconWarning | setForeground | topMost, timeoutSeconds, out response, false);
            return sent ? string.Empty : new Win32Exception(Marshal.GetLastWin32Error()).Message;
        }

        public static SessionProcessResult Run(uint sessionId, string filePath, string commandLine, int timeoutMilliseconds)
        {
            SessionProcessResult result = new SessionProcessResult();
            IntPtr userToken = IntPtr.Zero;
            IntPtr primaryToken = IntPtr.Zero;
            IntPtr environment = IntPtr.Zero;
            IntPtr readPipe = IntPtr.Zero;
            IntPtr writePipe = IntPtr.Zero;
            IntPtr nullInput = IntPtr.Zero;
            IntPtr attributeList = IntPtr.Zero;
            IntPtr handleList = IntPtr.Zero;
            bool attributeListReady = false;
            ProcessInformation process = new ProcessInformation();

            try
            {
                if (!WTSQueryUserToken(sessionId, out userToken)) { return Fail(result, "WTSQueryUserToken"); }
                if (!DuplicateTokenEx(userToken, MaximumAllowed, IntPtr.Zero, SecurityImpersonation, TokenPrimary, out primaryToken))
                {
                    return Fail(result, "DuplicateTokenEx");
                }
                if (!CreateEnvironmentBlock(out environment, primaryToken, false)) { return Fail(result, "CreateEnvironmentBlock"); }

                SecurityAttributes inheritable = new SecurityAttributes();
                inheritable.nLength = Marshal.SizeOf(typeof(SecurityAttributes));
                inheritable.bInheritHandle = 1;

                if (!CreatePipe(out readPipe, out writePipe, ref inheritable, 0)) { return Fail(result, "CreatePipe"); }
                if (!SetHandleInformation(readPipe, HandleFlagInherit, 0)) { return Fail(result, "SetHandleInformation"); }
                nullInput = CreateFileW("NUL", GenericRead, FileShareReadWrite, ref inheritable, OpenExisting, 0, IntPtr.Zero);
                if (nullInput == new IntPtr(-1))
                {
                    nullInput = IntPtr.Zero;
                    return Fail(result, "CreateFile NUL");
                }

                // Only these two handles cross into the user's process.
                IntPtr size = IntPtr.Zero;
                InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
                attributeList = Marshal.AllocHGlobal(size);
                if (!InitializeProcThreadAttributeList(attributeList, 1, 0, ref size)) { return Fail(result, "InitializeProcThreadAttributeList"); }
                attributeListReady = true;
                handleList = Marshal.AllocHGlobal(IntPtr.Size * 2);
                Marshal.WriteIntPtr(handleList, 0, writePipe);
                Marshal.WriteIntPtr(handleList, IntPtr.Size, nullInput);
                if (!UpdateProcThreadAttribute(attributeList, 0, new IntPtr(ProcThreadAttributeHandleList), handleList,
                    new IntPtr(IntPtr.Size * 2), IntPtr.Zero, IntPtr.Zero))
                {
                    return Fail(result, "UpdateProcThreadAttribute");
                }

                StartupInfoEx startup = new StartupInfoEx();
                startup.StartupInfo.cb = Marshal.SizeOf(typeof(StartupInfoEx));
                startup.StartupInfo.lpDesktop = "winsta0\\default";
                startup.StartupInfo.dwFlags = StartfUseStdHandles;
                startup.StartupInfo.hStdInput = nullInput;
                startup.StartupInfo.hStdOutput = writePipe;
                startup.StartupInfo.hStdError = writePipe;
                startup.lpAttributeList = attributeList;

                uint flags = CreateNoWindow | CreateUnicodeEnvironment | ExtendedStartupInfoPresent;
                if (!CreateProcessAsUserW(primaryToken, filePath, new StringBuilder(commandLine), IntPtr.Zero, IntPtr.Zero,
                    true, flags, environment, Path.GetDirectoryName(filePath), ref startup, out process))
                {
                    return Fail(result, "CreateProcessAsUser");
                }
                result.Started = true;

                // The parent's copy of the write end would keep the pipe open forever.
                CloseHandle(writePipe);
                writePipe = IntPtr.Zero;

                using (MemoryStream output = new MemoryStream())
                {
                    Stopwatch watch = Stopwatch.StartNew();
                    while (true)
                    {
                        // Drain while waiting, so a full pipe cannot block the child.
                        bool exited = WaitForSingleObject(process.hProcess, 20) == WaitObject0;
                        Drain(readPipe, output);
                        if (exited) { break; }
                        if (watch.ElapsedMilliseconds >= timeoutMilliseconds)
                        {
                            result.TimedOut = true;
                            TerminateProcess(process.hProcess, 1);
                            WaitForSingleObject(process.hProcess, 1000);
                            break;
                        }
                    }
                    result.Output = output.ToArray();
                }

                int exitCode;
                if (!result.TimedOut && GetExitCodeProcess(process.hProcess, out exitCode)) { result.ExitCode = exitCode; }
                return result;
            }
            finally
            {
                if (process.hThread != IntPtr.Zero) { CloseHandle(process.hThread); }
                if (process.hProcess != IntPtr.Zero) { CloseHandle(process.hProcess); }
                if (attributeListReady) { DeleteProcThreadAttributeList(attributeList); }
                if (attributeList != IntPtr.Zero) { Marshal.FreeHGlobal(attributeList); }
                if (handleList != IntPtr.Zero) { Marshal.FreeHGlobal(handleList); }
                if (nullInput != IntPtr.Zero) { CloseHandle(nullInput); }
                if (writePipe != IntPtr.Zero) { CloseHandle(writePipe); }
                if (readPipe != IntPtr.Zero) { CloseHandle(readPipe); }
                if (environment != IntPtr.Zero) { DestroyEnvironmentBlock(environment); }
                if (primaryToken != IntPtr.Zero) { CloseHandle(primaryToken); }
                if (userToken != IntPtr.Zero) { CloseHandle(userToken); }
            }
        }

        private static void Drain(IntPtr pipe, MemoryStream output)
        {
            byte[] buffer = new byte[4096];
            int available;
            int read;
            // Bounded per call so a child that never stops writing cannot hold off the timeout.
            for (int pass = 0; pass < 256; pass++)
            {
                if (!PeekNamedPipe(pipe, IntPtr.Zero, 0, IntPtr.Zero, out available, IntPtr.Zero) || available <= 0) { return; }
                if (!ReadFile(pipe, buffer, Math.Min(available, buffer.Length), out read, IntPtr.Zero) || read <= 0) { return; }
                if (output.Length < OutputLimit) { output.Write(buffer, 0, read); }
            }
        }

        private static SessionProcessResult Fail(SessionProcessResult result, string step)
        {
            result.Error = step + ": " + new Win32Exception(Marshal.GetLastWin32Error()).Message;
            return result;
        }
    }
}
'@
}

function Import-OpenPathSessionProcessType {
    if (-not ('OpenPath.SessionProcess' -as [type])) {
        Add-Type -TypeDefinition (Get-OpenPathSessionProcessSource) -Language CSharp -ErrorAction Stop
    }
}

function Send-OpenPathSessionMessage {
    <#
    .SYNOPSIS
        Shows a message on the screen of a session, without waiting for an answer.
    .DESCRIPTION
        Needs SYSTEM. Does not depend on any program of the user. Returns $true when
        Windows accepted it; never throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$SessionId,

        [Parameter(Mandatory = $true)]
        [string]$Message,

        [string]$Title = 'OpenPath',

        [int]$TimeoutSeconds = 120
    )

    try {
        Import-OpenPathSessionProcessType
        $failure = [OpenPath.SessionProcess]::Notify([uint32]$SessionId, $Title, $Message, $TimeoutSeconds)
    }
    catch {
        $failure = "$_"
    }
    if ($failure -and (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue)) {
        Write-OpenPathLog "Could not show a message in session ${SessionId}: $failure" -Level WARN
    }
    return (-not $failure)
}

function ConvertTo-OpenPathCommandLine {
    # Command line with the standard Windows quoting rules.
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [string[]]$Arguments = @()
    )

    $parts = @('"' + $FilePath + '"')
    foreach ($argument in @($Arguments)) {
        if ($argument -and $argument -notmatch '[\s"]') {
            $parts += $argument
            continue
        }
        $escaped = $argument -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1'
        $parts += '"' + $escaped + '"'
    }
    return ($parts -join ' ')
}

function Invoke-OpenPathSessionProcess {
    <#
    .SYNOPSIS
        Runs an executable as the user of a session and captures its standard output.
    .DESCRIPTION
        Needs SYSTEM. Returns Started, TimedOut, ExitCode and Output; never throws.
        Started is $false when the session has no user or the process cannot be created.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$SessionId,

        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [string[]]$Arguments = @(),

        [int]$TimeoutSeconds = 8
    )

    $result = [pscustomobject]@{ Started = $false; TimedOut = $false; ExitCode = -1; Output = '' }
    try {
        Import-OpenPathSessionProcessType
        $commandLine = ConvertTo-OpenPathCommandLine -FilePath $FilePath -Arguments $Arguments
        $run = [OpenPath.SessionProcess]::Run([uint32]$SessionId, $FilePath, $commandLine, $TimeoutSeconds * 1000)

        $result.Started = $run.Started
        $result.TimedOut = $run.TimedOut
        $result.ExitCode = $run.ExitCode
        # Only ASCII matters to callers (identifiers); other bytes are kept as best effort.
        $result.Output = [System.Text.Encoding]::UTF8.GetString($run.Output)
        if (-not $run.Started -and (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue)) {
            Write-OpenPathLog "Could not run a program in session ${SessionId}: $($run.Error)" -Level WARN
        }
    }
    catch {
        if (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "Could not run a program in session ${SessionId}: $_" -Level WARN
        }
    }
    return $result
}
