# Runs a built openpathd.exe on real Windows and attacks it from a standard
# account: pipe DACL, file ACLs, queue watcher, message pool and SCM lifecycle.
# Needs an elevated shell. Creates and removes a temporary local user.

#Requires -RunAsAdministrator
[CmdletBinding()]
param([Parameter(Mandatory = $true)][string]$BinaryPath)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public static class OpenPathdProbe
{
    const uint GENERIC_READ = 0x80000000, GENERIC_WRITE = 0x40000000, OPEN_EXISTING = 3;
    const uint FILE_WRITE_DATA = 0x2, FILE_WRITE_ATTRIBUTES = 0x100, SYNCHRONIZE = 0x100000;
    static readonly IntPtr Invalid = new IntPtr(-1);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LogonUserW(string user, string domain, string password, int type, int provider, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool ImpersonateLoggedOnUser(IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool RevertToSelf();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateNamedPipeW(string name, uint openMode, uint pipeMode, uint instances, uint outSize, uint inSize, uint timeout, IntPtr sa);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool WaitNamedPipeW(string name, uint timeout);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetNamedPipeHandleState(IntPtr pipe, ref uint mode, IntPtr count, IntPtr timeout);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteFile(IntPtr handle, byte[] data, int length, out int written, IntPtr overlapped);

    static int Open(string path, uint access)
    {
        IntPtr handle = CreateFileW(path, access, 7, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
        if (handle == Invalid) return Marshal.GetLastWin32Error();
        CloseHandle(handle);
        return 0;
    }

    // Exactly what OpenPath-NativeHost.exe does for one event.
    static int Send(string pipe, string line)
    {
        WaitNamedPipeW(pipe, 5);
        IntPtr handle = CreateFileW(pipe, FILE_WRITE_DATA | FILE_WRITE_ATTRIBUTES | SYNCHRONIZE, 0, IntPtr.Zero, OPEN_EXISTING, 0x80, IntPtr.Zero);
        if (handle == Invalid) return Marshal.GetLastWin32Error();
        try
        {
            uint noWait = 1;
            if (!SetNamedPipeHandleState(handle, ref noWait, IntPtr.Zero, IntPtr.Zero)) return Marshal.GetLastWin32Error();
            byte[] data = Encoding.UTF8.GetBytes(line + "\n");
            int written;
            if (!WriteFile(handle, data, data.Length, out written, IntPtr.Zero)) return Marshal.GetLastWin32Error();
            return written == data.Length ? 0 : -1;
        }
        finally { CloseHandle(handle); }
    }

    [StructLayout(LayoutKind.Sequential)] struct UnicodeString { public ushort Length, Max; public IntPtr Buffer; }
    [StructLayout(LayoutKind.Sequential)] struct ObjectAttributes { public int Length; public IntPtr Root, Name; public uint Attributes; public IntPtr Sd, Qos; }
    [StructLayout(LayoutKind.Sequential)] struct IoStatus { public IntPtr Status, Information; }
    [StructLayout(LayoutKind.Sequential)] struct SecurityAttributes { public int Length; public IntPtr Sd; public int Inherit; }
    [DllImport("ntdll.dll")]
    static extern int NtCreateNamedPipeFile(out IntPtr handle, uint access, ref ObjectAttributes attributes, out IoStatus io, uint share, uint disposition, uint options, uint type, uint readMode, uint completion, uint instances, uint inQuota, uint outQuota, ref long timeout);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(string sddl, int revision, out IntPtr sd, IntPtr size);

    // A pipe owned by the caller with the given DACL, open until the process ends.
    public static void CreateControlPipe(string leaf, string sddl)
    {
        SecurityAttributes sa = new SecurityAttributes { Length = Marshal.SizeOf(typeof(SecurityAttributes)) };
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, 1, out sa.Sd, IntPtr.Zero)) throw new Win32Exception();
        IntPtr pointer = Marshal.AllocHGlobal(Marshal.SizeOf(sa));
        Marshal.StructureToPtr(sa, pointer, false);
        if (CreateNamedPipeW(@"\\.\pipe\" + leaf, 1, 0, 255, 4096, 4096, 0, pointer) == Invalid) throw new Win32Exception();
    }

    // Another server instance asking for no data access at all, which only the
    // native API can do: the one right left to check is
    // FILE_CREATE_PIPE_INSTANCE. CreateNamedPipeW would also be refused for
    // lacking read access and so proves nothing.
    static int AddInstance(string leaf)
    {
        string path = @"\??\pipe\" + leaf;
        UnicodeString name = new UnicodeString { Length = (ushort)(path.Length * 2), Max = (ushort)(path.Length * 2 + 2), Buffer = Marshal.StringToHGlobalUni(path) };
        IntPtr pointer = Marshal.AllocHGlobal(Marshal.SizeOf(name));
        Marshal.StructureToPtr(name, pointer, false);
        ObjectAttributes attributes = new ObjectAttributes { Length = Marshal.SizeOf(typeof(ObjectAttributes)), Name = pointer, Attributes = 0x40 };
        IoStatus io; IntPtr handle; long timeout = -500000;
        int status = NtCreateNamedPipeFile(out handle, SYNCHRONIZE, ref attributes, out io, 2, 3, 0x20, 0, 0, 0, 255, 4096, 4096, ref timeout);
        if (status == 0) CloseHandle(handle);
        return status;
    }

    public static int[] Run(string user, string password, string pipe, string[] readable, string hidden, int burst)
    {
        IntPtr token;
        if (!LogonUserW(user, ".", password, 2, 0, out token)) throw new Win32Exception();
        try
        {
            if (!ImpersonateLoggedOnUser(token)) throw new Win32Exception();
            try
            {
                int explicitRights = Send(pipe, "{\"event\":\"reload-dns\"}");
                int addToControl = AddInstance("openpathd-control");
                int addToAgent = AddInstance(pipe.Substring(@"\\.\pipe\".Length));
                IntPtr squat = CreateNamedPipeW(pipe, 1, 0, 255, 0, 4096, 0, IntPtr.Zero);
                int createInstance = squat == Invalid ? Marshal.GetLastWin32Error() : 0;
                if (squat != Invalid) CloseHandle(squat);
                int readFailures = 0, writeAllowed = 0;
                foreach (string path in readable)
                {
                    if (Open(path, GENERIC_READ) != 0) readFailures++;
                    if (Open(path, GENERIC_WRITE) == 0) writeAllowed++;
                }
                int burstFailures = 0, burstError = 0;
                for (int i = 0; i < burst; i++)
                {
                    int error = Send(pipe, "{\"event\":\"status-ping\"}");
                    if (error != 0) { burstFailures++; burstError = error; }
                }
                return new[] { explicitRights, addToAgent, createInstance, readFailures, writeAllowed, Open(hidden, GENERIC_READ), burstFailures, addToControl, burstError };
            }
            finally { RevertToSelf(); }
        }
        finally { CloseHandle(token); }
    }
}
'@

$failures = [System.Collections.Generic.List[string]]::new()
function Confirm-That([bool]$Condition, [string]$Message) {
    if ($Condition) { Write-Host "ok   $Message" }
    else { Write-Host "FAIL $Message"; $failures.Add($Message) }
}

function Wait-For([scriptblock]$Condition, [int]$Seconds = 15) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        try { if (& $Condition) { return $true } } catch { Write-Verbose "$_" }
        Start-Sleep -Milliseconds 100
    } while ((Get-Date) -lt $deadline)
    return $false
}

function Write-DataFile([string]$Name, [string]$Text) {
    Set-Content -LiteralPath (Join-Path $data $Name) -Value $Text -Encoding UTF8
}

$binary = (Resolve-Path -LiteralPath $BinaryPath).Path
$suffix = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$root = Join-Path $env:ProgramData "openpathd-test-$suffix"
$data = Join-Path $root 'data'
$queue = Join-Path $data 'runtime-dependency-queue'
$overlay = Join-Path $data 'runtime-dependency-overlay.json'
$output = Join-Path $root 'stdout.log'
$user = "opd$suffix"
$password = "Pw1!$([Guid]::NewGuid().ToString('N'))"
$daemon = $null
$serviceInstalled = $false

try {
    New-Item -ItemType Directory -Path $queue -Force | Out-Null
    Copy-Item -LiteralPath $binary -Destination (Join-Path $root 'openpathd.exe')
    $binary = Join-Path $root 'openpathd.exe'
    & icacls.exe $data /inheritance:r /grant '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    Write-DataFile 'config.json' '{"primaryDNS":"203.0.113.1","secondaryDNS":"203.0.113.2","captivePortalDomains":["portal.school.org"]}'
    Write-DataFile 'whitelist.txt' 'allowed.org'
    Write-DataFile 'runtime-dependency-queue\a.json' '{"anchorHost":"allowed.org","dependencyHost":"first.cdn.net","requestType":"script"}'

    # Service lifecycle first, while there is no engine record: the service
    # must run without taking port 53.
    if (Get-Service -Name OpenPathAgentSvc -ErrorAction SilentlyContinue) {
        throw 'OpenPathAgentSvc already exists on this machine; refusing to replace it.'
    }
    & $binary --install-service --root $root
    Confirm-That ($LASTEXITCODE -eq 0) 'the service installs'
    $serviceInstalled = $true
    Start-Service OpenPathAgentSvc
    Confirm-That ((Get-Service OpenPathAgentSvc).Status -eq 'Running') 'the service starts'
    $state = Join-Path $data 'openpathd-state.json'
    Confirm-That (Wait-For { -not (Get-Content $state -Raw | ConvertFrom-Json).dnsListening }) 'without a record it stays off port 53'
    Confirm-That ((& sc.exe qfailure OpenPathAgentSvc) -join "`n" -match '1000') 'recovery actions are configured'
    Stop-Service OpenPathAgentSvc
    Confirm-That ((Get-Service OpenPathAgentSvc).Status -eq 'Stopped') 'the service stops'
    & $binary --uninstall-service
    Confirm-That ($LASTEXITCODE -eq 0) 'the service uninstalls'
    $serviceInstalled = $false

    Write-DataFile 'dns-engine.json' '{"activeEngine":"openpathd","phase":"stable"}'
    $daemon = Start-Process -FilePath $binary -PassThru -NoNewWindow `
        -ArgumentList @('--console', '--root', "`"$root`"", '--dns-address', '127.0.0.1:0') `
        -RedirectStandardOutput $output -RedirectStandardError (Join-Path $root 'stderr.log')
    Confirm-That (Wait-For { Select-String -LiteralPath $output -Pattern '^listening ' -Quiet }) 'the daemon listens'
    Confirm-That (Wait-For { (Get-Content $overlay -Raw | ConvertFrom-Json).appliedGeneration -eq 1 }) 'the pending queue is applied and stamped'
    Write-Host "state: $(Get-Content $state -Raw)"

    New-LocalUser -Name $user -Password (ConvertTo-SecureString $password -AsPlainText -Force) -PasswordNeverExpires | Out-Null
    Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $user

    # Rewritten by the daemon above, so their ACL went through a replacement.
    $readable = @((Join-Path $data 'runtime-dependency-worker-state.json'), $overlay)
    $burst = 500
    # Same DACL plus FILE_CREATE_PIPE_INSTANCE, to show the attempt can succeed.
    [OpenPathdProbe]::CreateControlPipe('openpathd-control', 'D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x00120196;;;BU)')
    $result = [OpenPathdProbe]::Run($user, $password, '\\.\pipe\OpenPathAgentControl', $readable, $state, $burst)
    Confirm-That ($result[0] -eq 0) "explicit write rights deliver a message (error $($result[0]))"
    Confirm-That ($result[7] -eq 0) "control: with FILE_CREATE_PIPE_INSTANCE a student can add an instance (status $($result[7]))"
    Confirm-That ($result[1] -eq -1073741790) "a student cannot add an instance to the agent pipe (status $($result[1]))"
    Confirm-That ($result[2] -eq 5) "CreateNamedPipeW is denied (error $($result[2]))"
    Confirm-That ($result[3] -eq 0) 'the student reads the worker state and the overlay'
    Confirm-That ($result[4] -eq 0) 'the student cannot write them'
    Confirm-That ($result[5] -eq 5) "other state files stay private (error $($result[5]))"
    Confirm-That ($result[6] -eq 0) "a burst of $burst clients never finds the pipe busy ($($result[6]) failed, last error $($result[8]))"
    Confirm-That (Wait-For { Select-String -LiteralPath $output -Pattern 'pipe message: ReloadDns' -Quiet }) 'the daemon received the message'
    $pings = { @(Select-String -LiteralPath $output -Pattern 'pipe message: StatusPing').Count }
    Confirm-That (Wait-For { (& $pings) -eq $burst }) "the daemon received the whole burst ($(& $pings)/$burst)"

    # What a script does to confirm its change: compare with Get-FileHash.
    Write-DataFile 'whitelist.txt' "allowed.org`r`nother.org"
    $hash = (Get-FileHash -LiteralPath (Join-Path $data 'whitelist.txt') -Algorithm SHA256).Hash
    Confirm-That (Wait-For { (Get-Content $state -Raw | ConvertFrom-Json).appliedInputs.'whitelist.txt' -eq $hash } 2) 'the new whitelist is confirmed within 2 s'

    # No pipe message: only the directory watcher can notice this one.
    Write-DataFile 'runtime-dependency-queue\b.json' '{"anchorHost":"allowed.org","dependencyHost":"second.cdn.net","requestType":"script"}'
    Confirm-That (Wait-For { (Get-Content $overlay -Raw | ConvertFrom-Json).appliedGeneration -eq 2 } 5) 'the watcher applies an unannounced request'

    $health = & $binary --health-check --root $root
    Write-Host "health-check (exit $LASTEXITCODE): $health"
    Confirm-That (($health | ConvertFrom-Json).probe) 'the health check answers the control probe'
}
finally {
    if ($daemon -and -not $daemon.HasExited) { Stop-Process -Id $daemon.Id -Force; $daemon.WaitForExit(5000) | Out-Null }
    if ($serviceInstalled) {
        Stop-Service OpenPathAgentSvc -ErrorAction SilentlyContinue
        & sc.exe delete OpenPathAgentSvc | Out-Null
    }
    if (Get-LocalUser -Name $user -ErrorAction SilentlyContinue) { Remove-LocalUser -Name $user }
    if ($failures.Count -gt 0) {
        Get-ChildItem (Join-Path $data 'logs'), (Join-Path $root 'stderr.log') -File -Recurse -ErrorAction SilentlyContinue |
            ForEach-Object { Write-Host "--- $($_.Name)"; Get-Content $_.FullName -Tail 40 }
    }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failures.Count -gt 0) { throw "openpathd Windows checks failed: $($failures -join '; ')" }
