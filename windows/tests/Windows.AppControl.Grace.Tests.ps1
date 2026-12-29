Describe "AppControl classroom app grace" {
    BeforeAll {
        $script:InternalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal"
        $script:WindowsRoot = Join-Path $PSScriptRoot ".."
        . (Join-Path $script:InternalPath "AppControl.Catalog.ps1")
        . (Join-Path $script:InternalPath "AppControl.ClassroomState.ps1")
        . (Join-Path $script:InternalPath "AppControl.Posture.ps1")
        . (Join-Path $script:InternalPath "Common.Whitelist.Sections.ps1")
        . (Join-Path $script:InternalPath "EndpointPolicyState.ps1")
        . (Join-Path $script:InternalPath "CapabilityStorage.ps1")
        . (Join-Path $script:InternalPath "AppControl.Grace.ps1")

        if (-not (Get-Command Write-OpenPathLog -ErrorAction SilentlyContinue)) {
            function global:Write-OpenPathLog { param($Message, $Level) }
        }
        if (-not (Get-Command Get-CimInstance -ErrorAction SilentlyContinue)) {
            function global:Get-CimInstance { param($ClassName, $ErrorAction) }
        }
        if (-not (Get-Command Invoke-CimMethod -ErrorAction SilentlyContinue)) {
            function global:Invoke-CimMethod { param($InputObject, $MethodName, $ErrorAction) }
        }
        if (-not (Get-Command Get-LocalGroup -ErrorAction SilentlyContinue)) {
            function global:Get-LocalGroup { param($Name, $SID, $ErrorAction) }
        }
        if (-not (Get-Command Get-LocalGroupMember -ErrorAction SilentlyContinue)) {
            function global:Get-LocalGroupMember { param($Group, $SID, $ErrorAction) }
        }
        if (-not (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue)) {
            function global:Get-AppLockerPolicy { param([switch]$Effective, [switch]$Local, [switch]$Xml, $ErrorAction) }
        }
        if (-not (Get-Command Get-AppLockerFileInformation -ErrorAction SilentlyContinue)) {
            function global:Get-AppLockerFileInformation { param($Path, $ErrorAction) }
        }
        if (-not (Get-Command Get-AuthenticodeSignature -ErrorAction SilentlyContinue)) {
            function global:Get-AuthenticodeSignature { param($LiteralPath, $FilePath, $ErrorAction) }
        }
        if (-not (Get-Command Test-AppLockerPolicy -ErrorAction SilentlyContinue)) {
            function global:Test-AppLockerPolicy { param($XmlPolicy, $Path, $User, $ErrorAction) }
        }
        if (-not (Get-Command taskkill.exe -ErrorAction SilentlyContinue)) {
            function global:taskkill.exe { param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments) }
        }
        if (-not (Get-Command New-ScheduledTaskTrigger -ErrorAction SilentlyContinue)) {
            function global:New-ScheduledTaskTrigger { param([switch]$Once, [datetime]$At) }
        }
        if (-not (Get-Command Set-ScheduledTask -ErrorAction SilentlyContinue)) {
            function global:Set-ScheduledTask { param($TaskName, $Trigger, $ErrorAction) }
        }
        if (-not (Get-Command Set-OpenPathStudentGraceFileAcl -ErrorAction SilentlyContinue)) {
            function global:Set-OpenPathStudentGraceFileAcl { param($Path, $UserSid) }
        }        function global:New-TestProcess {
        param(
            [int]$ProcessId,
            [string]$Path,
            [string]$UserSid,
            [datetime]$CreationDate = ([datetime]::new(2026, 12, 18, 10, 0, 0, [System.DateTimeKind]::Utc)),
            [int]$SessionId = 1
        )
        [pscustomobject]@{
            ProcessId      = $ProcessId
            CreationDate   = $CreationDate
            ExecutablePath = $Path
            SessionId      = $SessionId
            UserSid        = $UserSid
        }
    }

    }

    BeforeEach {
        $script:Root = Join-Path $TestDrive ("grace-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path (Join-Path $script:Root "data") -Force | Out-Null
        $script:ConfigPath = Join-Path (Join-Path $script:Root "data") "config.json"
        $script:WhitelistPath = Join-Path (Join-Path $script:Root "data") "whitelist.txt"
        $script:StalePath = Join-Path (Join-Path $script:Root "data") "stale-failsafe-state.json"
        Set-Content -LiteralPath $script:WhitelistPath -Value "example.org" -Encoding UTF8
        $script:Config = [pscustomobject]@{
            appControlProfile      = "ManagedBrowserCompatibility"
            nonAdminAppControlMode = "Enforced"
            appControlCommitState  = "committed"
            activeAppControlProfile = "ManagedBrowserCompatibility"
            classroomAppControl    = [pscustomobject]@{
                available            = $true
                approvedApplications = @()
            }
        }
        $script:WriteConfig = {
            $json = $script:Config | ConvertTo-Json -Depth 12
            [System.IO.File]::WriteAllText($script:ConfigPath, $json, [System.Text.UTF8Encoding]::new($false))
        }
        & $script:WriteConfig

        $script:Student1 = "S-1-5-21-1000-1001"
        $script:Student2 = "S-1-5-21-1000-1002"
        $script:AdminSid = "S-1-5-21-1000-500"
        $script:RestrictedGroupSid = "S-1-5-21-1000-2000"
        $script:GroupMembers = @{
            $script:RestrictedGroupSid = @($script:Student1, $script:Student2)
            "OpenPath-Restricted"      = @($script:Student1, $script:Student2)
            "S-1-5-32-544"            = @($script:AdminSid)
            "Administrators"           = @($script:AdminSid)
        }
        $script:GroupSids = @{
            "OpenPath-Restricted"      = $script:RestrictedGroupSid
            $script:RestrictedGroupSid = "OpenPath-Restricted"
            "Administrators"           = "S-1-5-32-544"
            "S-1-5-32-544"            = "Administrators"
        }
        $script:CimProcesses = @()
        $script:CimFullListings = 0
        $script:CimSingleReads = 0
        $script:CimSingleProcesses = @{}
        $script:CimSingleErrors = @{}
        $script:OnTaskkill = $null
        $script:AllowedPaths = @()
        $script:PolicyCalls = [System.Collections.Generic.List[string]]::new()
        $script:TaskkillCalls = [System.Collections.Generic.List[string]]::new()
        $script:TaskkillExitCode = 0
        $script:TaskkillError = ''
        $script:SetTaskCalls = [System.Collections.Generic.List[object]]::new()
        $script:AclCalls = [System.Collections.Generic.List[object]]::new()
        $script:EffectivePolicyXml = '<AppLockerPolicy Version="1" />'
        $script:ActiveExePolicyXml = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Path="*\*" /></RuleCollection></AppLockerPolicy>'
        $script:SessionMessages = [System.Collections.Generic.List[object]]::new()
        $script:SessionMessageResult = $true
        $script:SessionMessageThrows = $false

        function global:Get-OpenPathRestrictedGroupSid { $script:RestrictedGroupSid }
        function global:Get-LocalGroup {
            param($Name, $SID, $ErrorAction)
            $key = if ($SID) { [string]$SID } elseif ($Name) { [string]$Name } else { "" }
            $nameValue = if ($script:GroupSids.ContainsKey($key)) { $script:GroupSids[$key] } else { $key }
            return [pscustomobject]@{
                Name = if ($nameValue -eq "Administrators" -or $key -eq "S-1-5-32-544") { "Administrators" } else { "OpenPath-Restricted" }
                SID  = [pscustomobject]@{ Value = if ($nameValue -eq "Administrators" -or $key -eq "S-1-5-32-544") { "S-1-5-32-544" } else { $script:RestrictedGroupSid } }
            }
        }
        function global:Get-LocalGroupMember {
            param($Group, $SID, $ErrorAction)
            $key = if ($SID) { [string]$SID } elseif ($Group) { [string]$Group } else { "" }
            $members = if ($script:GroupMembers.ContainsKey($key)) { @($script:GroupMembers[$key]) } else { @() }
            return @($members | ForEach-Object { [pscustomobject]@{ SID = [pscustomobject]@{ Value = [string]$_ } } })
        }
        function global:Get-CimInstance {
            param($ClassName, $Filter, $ErrorAction)
            if ($Filter) {
                $script:CimSingleReads++
                $match = [regex]::Match([string]$Filter, 'ProcessId\s*=\s*(\d+)')
                $wantedPid = if ($match.Success) { [int]$match.Groups[1].Value } else { 0 }
                if ($script:CimSingleErrors.ContainsKey($wantedPid)) { throw [string]$script:CimSingleErrors[$wantedPid] }
                if ($script:CimSingleProcesses.ContainsKey($wantedPid)) {
                    $single = $script:CimSingleProcesses[$wantedPid]
                    if ($null -eq $single) { return @() }
                    return @($single)
                }
                return @($script:CimProcesses | Where-Object { [int]$_.ProcessId -eq $wantedPid })
            }
            $script:CimFullListings++
            return @($script:CimProcesses)
        }
        function global:Invoke-CimMethod {
            param($InputObject, $MethodName, $ErrorAction)
            return [pscustomobject]@{ Sid = [string]$InputObject.UserSid }
        }
        function global:Get-AppLockerPolicy {
            param([switch]$Effective, [switch]$Local, [switch]$Xml, $ErrorAction)
            return $script:EffectivePolicyXml
        }
        function global:Test-AppLockerPolicy {
            param($XmlPolicy, $Path, $User, $ErrorAction)
            $script:PolicyCalls.Add([string]$Path + "|" + [string]$User)
            $decision = if (@($script:AllowedPaths) -contains [string]$Path) { "Allowed" } else { "Denied" }
            return @([pscustomobject]@{ FilePath = [string]$Path; PolicyDecision = $decision })
        }
        function global:Get-AppLockerFileInformation {
            param($Path, $ErrorAction)
            $leaf = (Get-OpenPathAppGraceFileName -Path ([string]$Path)).ToUpperInvariant()
            if ($leaf -eq "CODE.EXE") {
                return [pscustomobject]@{
                    Publisher = [pscustomobject]@{
                        PublisherName = "O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US"
                        ProductName   = "VISUAL STUDIO CODE"
                    }
                }
            }
            if ($leaf -eq "NOTEPAD.EXE") {
                return [pscustomobject]@{
                    Publisher = [pscustomobject]@{
                        PublisherName = "O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US"
                        ProductName   = "WINDOWS NOTEPAD"
                    }
                }
            }
            if ($leaf -eq "CHROME.EXE") {
                return [pscustomobject]@{
                    Publisher = [pscustomobject]@{
                        PublisherName = "O=GOOGLE LLC, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US"
                        ProductName   = "GOOGLE CHROME"
                    }
                }
            }
            return [pscustomobject]@{
                Publisher = [pscustomobject]@{
                    PublisherName = "O=EXAMPLE, L=EXAMPLE, S=EXAMPLE, C=US"
                    ProductName   = [System.IO.Path]::GetFileNameWithoutExtension([string]$Path).ToUpperInvariant()
                }
            }
        }
        function global:taskkill.exe {
            param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
            $script:TaskkillCalls.Add(($Arguments -join " "))
            if ($null -ne $script:OnTaskkill) { & $script:OnTaskkill $Arguments }
            $global:LASTEXITCODE = [int]$script:TaskkillExitCode
            if ($script:TaskkillError) { Write-Error $script:TaskkillError }
        }
        function global:New-ScheduledTaskTrigger {
            param([switch]$Once, [datetime]$At)
            return [pscustomobject]@{ Once = [bool]$Once; At = $At; Enabled = $true }
        }
        function global:Set-ScheduledTask {
            param($TaskName, $Trigger, $ErrorAction)
            $script:SetTaskCalls.Add([pscustomobject]@{ TaskName = [string]$TaskName; Trigger = $Trigger })
        }
        Mock Set-OpenPathStudentGraceFileAcl {
            param($Path, $UserSid)
            $script:AclCalls.Add([pscustomobject]@{ Path = [string]$Path; UserSid = [string]$UserSid })
        }
        Mock Set-OpenPathAppGraceLedgerAcl { }
        Mock Set-OpenPathAppGraceDirectoryAcl { }
        Mock Send-OpenPathSessionMessage {
            param($SessionId, $Message, $Title, $TimeoutSeconds)
            if ($script:SessionMessageThrows) { throw 'session message failed' }
            $script:SessionMessages.Add([pscustomobject]@{
                    SessionId      = [int]$SessionId
                    Message        = [string]$Message
                    Title          = [string]$Title
                    TimeoutSeconds = [int]$TimeoutSeconds
                })
            return [bool]$script:SessionMessageResult
        }
        function global:Set-OpenPathCapabilityStorageAcl {
            param($Path, $Profile)
        }
        function global:New-GraceNoticeEntry {
            param([AllowNull()][string]$DisplayName = '', [string]$Key = 'app')
            return [pscustomobject]@{
                userSid       = [string]$script:Student1
                imagePath     = "C:/Apps/$Key.exe"
                productName   = "NOTICE $Key"
                publisherName = "O=$Key"
                requestable   = $true
                deadlineUtc   = "2026-12-18T10:02:00Z"
                displayName   = [string]$DisplayName
            }
        }
    }


    It "keeps the grace directory private: no Users listing, no inherited Users read" {
        $sddl = Get-OpenPathAppGraceDirectorySddl
        $sddl | Should -Match '^O:SYG:BAD:P'
        $sddl | Should -Match '\(A;OICI;FA;;;SY\)'
        $sddl | Should -Match '\(A;OICI;FA;;;BA\)'
        $userAces = @([regex]::Matches($sddl, '\(A;[^;]*;[^;]*;;;(BU|S-1-5-32-545)\)') | ForEach-Object { $_.Value })
        $userAces | Should -Be @('(A;;0x100020;;;BU)')

        $script:StorageAclProfiles = [System.Collections.Generic.List[string]]::new()
        Mock Set-OpenPathCapabilityStorageAcl { param($Path, $Profile) $script:StorageAclProfiles.Add([string]$Profile) }
        Write-OpenPathAppGraceUserFiles -OpenPathRoot $script:Root -Entries @([pscustomobject]@{
                userSid = $script:Student1; imagePath = 'C:\Apps\Tool.exe'; productName = 'TOOL'
                publisherName = 'O=EXAMPLE, C=US'; requestable = $true; deadlineUtc = '2026-12-18T10:02:00Z'
            })
        @($script:StorageAclProfiles) | Should -Not -Contain 'StudentStateRead'
        @($script:AclCalls | Where-Object { $_.UserSid -eq $script:Student1 }).Count | Should -BeGreaterThan 0
    }

    It "skips a student process whose path cannot be read and still graces the others" {
        # Windows starts the protected DefenderSessionHelper.exe in every student session;
        # even SYSTEM gets no ExecutablePath for it.
        $now = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 9068 -Path "" -UserSid $script:Student1 -CreationDate $now.UtcDateTime),
            (New-TestProcess -ProcessId 3340 -Path "C:\Users\alumno\Downloads\portable-tool.exe" -UserSid $script:Student1 -CreationDate $now.UtcDateTime)
        )

        $ledger = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $now -GraceSeconds 120

        @($ledger.entries | ForEach-Object { [int]$_.processId }) | Should -Be @(3340)
        @($script:PolicyCalls | Where-Object { [string]::IsNullOrWhiteSpace($_) }).Count | Should -Be 0
    }

    It "answers not allowed for an empty path instead of failing parameter binding" {
        Test-OpenPathProcessAllowedByEffectivePolicy -ExecutablePath "" -UserSid $script:Student1 -PolicyXml $script:EffectivePolicyXml | Should -BeFalse
        Test-OpenPathProcessAllowedByEffectivePolicy -ExecutablePath "C:\Apps\Tool.exe" -UserSid "" -PolicyXml $script:EffectivePolicyXml | Should -BeFalse
    }

    It "records a disallowed student process with a 120 second deadline and a path-free per-user file" {
        $now = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 4242 -Path "C:\Users\alumno\AppData\Local\Programs\Microsoft VS Code\Code.exe" -UserSid $script:Student1 -CreationDate $now.UtcDateTime)
        )

        $ledger = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $now -GraceSeconds 120

        @($ledger.entries).Count | Should -Be 1
        $entry = @($ledger.entries)[0]
        $entry.processId | Should -Be 4242
        $entry.creationDateUtcTicks | Should -Be $now.UtcDateTime.Ticks
        $entry.userSid | Should -Be $script:Student1
        $entry.imagePath | Should -Be "C:\Users\alumno\AppData\Local\Programs\Microsoft VS Code\Code.exe"
        $entry.publisherName | Should -Be "O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US"
        $entry.productName | Should -Be "VISUAL STUDIO CODE"
        $entry.requestable | Should -BeTrue
        ([DateTimeOffset]::Parse([string]$entry.deadlineUtc, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)) - $now).TotalSeconds | Should -Be 120

        $saved = Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root
        @($saved.entries).Count | Should -Be 1
        $graceDir = Get-OpenPathCapabilityStoragePath -Name StudentAppGraceRoot -OpenPathRoot $script:Root
        $sidFile = Join-Path $graceDir ($script:Student1 + ".json")
        Test-Path -LiteralPath $sidFile -PathType Leaf | Should -BeTrue
        $raw = Get-Content -LiteralPath $sidFile -Raw -Encoding UTF8
        $raw | Should -Not -Match ([regex]::Escape("C:\Users\alumno"))
        $raw | Should -Not -Match "imagePath"
        $sidState = $raw | ConvertFrom-Json
        @($sidState.entries).Count | Should -Be 1
        $userEntry = @($sidState.entries)[0]
        $userEntry.imageName | Should -Be "Code.exe"
        $userEntry.productName | Should -Be "VISUAL STUDIO CODE"
        $userEntry.publisherName | Should -Be "O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US"
        $userEntry.requestable | Should -BeTrue
        if ($userEntry.deadlineUtc -is [datetime]) {
            $userEntry.deadlineUtc.ToUniversalTime() | Should -Be ([DateTimeOffset]::Parse([string]$entry.deadlineUtc, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)).UtcDateTime)
        }
        else {
            ([DateTimeOffset]::Parse([string]$userEntry.deadlineUtc) - [DateTimeOffset]::Parse([string]$entry.deadlineUtc, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))).TotalSeconds | Should -Be 0
        }
        $userEntry.PSObject.Properties.Name | Should -Not -Contain "imagePath"
        @($script:AclCalls | Where-Object { $_.UserSid -eq $script:Student1 }).Count | Should -BeGreaterThan 0
    }

    It "lists each program once per student with its earliest deadline and readable name" {
        # VS Code runs ~9 Code.exe processes; the student must see one row and one request button.
        Mock Get-OpenPathAppGraceDisplayName { param($Path) if ([string]$Path -like '*\Code.exe') { 'Visual Studio Code' } else { '' } }
        $code = "C:\Users\alumno\AppData\Local\Programs\Microsoft VS Code\Code.exe"
        $tool = "C:\Users\alumno\Downloads\portable-tool.exe"
        $msPublisher = "O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US"
        $entries = @(
            [pscustomobject]@{ userSid = $script:Student1; imagePath = $code; publisherName = $msPublisher; productName = "VISUAL STUDIO CODE"; requestable = $true; deadlineUtc = "2026-12-18T10:02:30.0000000+00:00" },
            [pscustomobject]@{ userSid = $script:Student1; imagePath = $code; publisherName = $msPublisher; productName = "VISUAL STUDIO CODE"; requestable = $true; deadlineUtc = "2026-12-18T10:02:00.0000000+00:00" },
            [pscustomobject]@{ userSid = $script:Student1; imagePath = $tool; publisherName = ""; productName = ""; requestable = $false; deadlineUtc = "2026-12-18T10:02:10.0000000+00:00" },
            [pscustomobject]@{ userSid = $script:Student1; imagePath = $tool; publisherName = ""; productName = ""; requestable = $false; deadlineUtc = "2026-12-18T10:02:10.0000000+00:00" },
            [pscustomobject]@{ userSid = $script:Student2; imagePath = $code; publisherName = $msPublisher; productName = "VISUAL STUDIO CODE"; requestable = $true; deadlineUtc = "2026-12-18T10:03:00.0000000+00:00" }
        )

        Write-OpenPathAppGraceUserFiles -OpenPathRoot $script:Root -Entries $entries

        $graceDir = Get-OpenPathCapabilityStoragePath -Name StudentAppGraceRoot -OpenPathRoot $script:Root
        $first = @((Get-Content -LiteralPath (Join-Path $graceDir ($script:Student1 + ".json")) -Raw -Encoding UTF8 | ConvertFrom-Json).entries)
        $first.Count | Should -Be 2
        $vsCode = @($first | Where-Object { $_.productName -eq "VISUAL STUDIO CODE" })[0]
        $vsCode.displayName | Should -Be "Visual Studio Code"
        (ConvertTo-OpenPathAppGraceUtc -Value $vsCode.deadlineUtc) | Should -Be (ConvertTo-OpenPathAppGraceUtc -Value "2026-12-18T10:02:00Z")
        @($first | Where-Object { $_.imageName -eq "portable-tool.exe" }).Count | Should -Be 1
        @($first | Where-Object { $_.imageName -eq "portable-tool.exe" })[0].displayName | Should -Be "portable-tool.exe"
        @((Get-Content -LiteralPath (Join-Path $graceDir ($script:Student2 + ".json")) -Raw -Encoding UTF8 | ConvertFrom-Json).entries).Count | Should -Be 1
    }

    It "keeps each process deadline when another process appears in a later scan" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $a = New-TestProcess -ProcessId 101 -Path "C:\Program Files\A\a.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime
        $b = New-TestProcess -ProcessId 202 -Path "C:\Program Files\B\b.exe" -UserSid $script:Student1 -CreationDate $t0.AddSeconds(60).UtcDateTime
        $script:CimProcesses = @($a)

        $first = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120
        $deadlineA = [DateTimeOffset]::Parse([string]@($first.entries)[0].deadlineUtc) # ps-culture-allow: ISO-8601 UTC test vector

        $script:CimProcesses = @($a, $b)
        $t60 = $t0.AddSeconds(60)
        $second = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t60 -GraceSeconds 120

        @($second.entries).Count | Should -Be 2
        $entryA = @($second.entries | Where-Object { $_.processId -eq 101 })[0]
        $entryB = @($second.entries | Where-Object { $_.processId -eq 202 })[0]
        [DateTimeOffset]::Parse([string]$entryA.deadlineUtc) | Should -Be $deadlineA # ps-culture-allow: ISO-8601 UTC test vector
        ([DateTimeOffset]::Parse([string]$entryB.deadlineUtc) - $t60).TotalSeconds | Should -Be 120 # ps-culture-allow: ISO-8601 UTC test vector
        ([DateTimeOffset]::Parse([string]$entryB.deadlineUtc) - $t0).TotalSeconds | Should -Be 180 # ps-culture-allow: ISO-8601 UTC test vector
    }

    It "excludes administrators and writes one private file per student" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 1 -Path "C:\Windows\System32\notepad.exe" -UserSid $script:AdminSid -CreationDate $t0.UtcDateTime),
            (New-TestProcess -ProcessId 2 -Path "C:\Users\alumno1\AppData\Local\Programs\Microsoft VS Code\Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime),
            (New-TestProcess -ProcessId 3 -Path "C:\Windows\System32\notepad.exe" -UserSid $script:Student2 -CreationDate $t0.UtcDateTime)
        )

        $ledger = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        @($ledger.entries).Count | Should -Be 2
        @($ledger.entries | Where-Object { $_.processId -eq 1 }).Count | Should -Be 0
        $graceDir = Get-OpenPathCapabilityStoragePath -Name StudentAppGraceRoot -OpenPathRoot $script:Root
        $file1 = Join-Path $graceDir ($script:Student1 + ".json")
        $file2 = Join-Path $graceDir ($script:Student2 + ".json")
        Test-Path -LiteralPath $file1 -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath $file2 -PathType Leaf | Should -BeTrue
        $state1 = Get-Content -LiteralPath $file1 -Raw -Encoding UTF8 | ConvertFrom-Json
        $state2 = Get-Content -LiteralPath $file2 -Raw -Encoding UTF8 | ConvertFrom-Json
        @($state1.entries).Count | Should -Be 1
        @($state2.entries).Count | Should -Be 1
        @($state1.entries)[0].productName | Should -Be "VISUAL STUDIO CODE"
        @($state2.entries)[0].productName | Should -Be "WINDOWS NOTEPAD"
    }

    It "re-reads the clock before enforcement when the cycle has no NowUtc" {
        $now = [DateTimeOffset]::UtcNow
        $process = New-TestProcess -ProcessId 1301 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $now.UtcDateTime -SessionId 1
        $script:CimProcesses = @($process)
        $deadline = $now.AddSeconds(2)
        $ledger = [pscustomobject]@{
            schemaVersion     = 1
            desiredState      = "free"
            classroomListHash = ""
            featureActive     = $true
            updatedAt         = $now.ToString("o")
            entries           = @(
                [pscustomobject]@{
                    processId            = 1301
                    creationDateUtcTicks = $now.UtcDateTime.Ticks
                    userSid              = $script:Student1
                    imagePath            = $process.ExecutablePath
                    publisherName        = "O=EXAMPLE"
                    productName          = "CODE"
                    requestable          = $true
                    deadlineUtc          = $deadline.ToString("o")
                }
            )
        }
        [System.IO.File]::WriteAllText((Get-OpenPathAppGraceLedgerPath -OpenPathRoot $script:Root), ($ledger | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))
        Mock Update-OpenPathAppGraceLedger { Start-Sleep -Seconds 3 }

        Invoke-OpenPathAppGraceCycle -OpenPathRoot $script:Root | Out-Null

        $script:TaskkillCalls.Count | Should -Be 1
        @((Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root).entries).Count | Should -Be 0
    }

    It "marks a process allowed during grace as allowed-now and never calls taskkill" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $process = New-TestProcess -ProcessId 1234 -Path "C:\Users\alumno\AppData\Local\Programs\Microsoft VS Code\Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime
        $script:CimProcesses = @($process)
        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120
        $script:AllowedPaths = @($process.ExecutablePath)

        $outcomes = @(Invoke-OpenPathAppGraceEnforcement -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(121))

        @($outcomes).Count | Should -Be 1
        $outcomes[0].ProcessId | Should -Be 1234
        $outcomes[0].Outcome | Should -Be "allowed-now"
        $script:TaskkillCalls.Count | Should -Be 0
        @((Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root).entries).Count | Should -Be 0
    }

    It "cancels the grace state and closes nothing when the classroom becomes free" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $process = New-TestProcess -ProcessId 777 -Path "C:\Users\alumno\AppData\Local\Programs\Microsoft VS Code\Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime
        $script:CimProcesses = @($process)
        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120
        $graceDir = Get-OpenPathCapabilityStoragePath -Name StudentAppGraceRoot -OpenPathRoot $script:Root
        Set-Content -LiteralPath $script:WhitelistPath -Value "#DESACTIVADO" -Encoding UTF8

        $null = Invoke-OpenPathAppGraceCycle -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(121)

        Test-Path -LiteralPath (Get-OpenPathAppGraceLedgerPath -OpenPathRoot $script:Root) | Should -BeFalse
        @(Get-ChildItem -LiteralPath $graceDir -File -ErrorAction SilentlyContinue).Count | Should -Be 0
        $script:TaskkillCalls.Count | Should -Be 0
        @($script:SetTaskCalls | Where-Object { $_.Trigger.Enabled -eq $false }).Count | Should -BeGreaterThan 0
        $scriptContent = Get-Content -LiteralPath (Join-Path $script:WindowsRoot "scripts\Invoke-OpenPathAppGrace.ps1") -Raw
        $scriptContent | Should -Match "exit \(Invoke-OpenPathAppGraceTask -OpenPathRoot \`$OpenPathRoot\)"
    }

    It "rescans when a new class period starts after an emptied ledger from the previous one" {
        # Lab sequence: class -> grace closes the apps (ledger stays with no entries) ->
        # free (the empty ledger does not start the grace task) -> apps opened -> class.
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        Write-OpenPathAppControlClassroomState -OpenPathRoot $script:Root -DesiredState class -ListHash ""
        $script:CimProcesses = @(New-TestProcess -ProcessId 916 -Path "C:\Users\alumno\AppData\Local\Programs\Microsoft VS Code\Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime)
        $null = Invoke-OpenPathAppGraceCycle -OpenPathRoot $script:Root -NowUtc $t0
        $null = Invoke-OpenPathAppGraceCycle -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(121)
        $script:TaskkillCalls.Count | Should -Be 1
        $script:CimProcesses = @()
        @((Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root).entries).Count | Should -Be 0

        Set-Content -LiteralPath $script:WhitelistPath -Value "#DESACTIVADO" -Encoding UTF8
        Write-OpenPathAppControlClassroomState -OpenPathRoot $script:Root -DesiredState free -ListHash ""
        $t1 = $t0.AddSeconds(300)
        $script:CimProcesses = @(New-TestProcess -ProcessId 3688 -Path "C:\Users\alumno\Downloads\portable-tool.exe" -UserSid $script:Student1 -CreationDate $t1.UtcDateTime)
        Set-Content -LiteralPath $script:WhitelistPath -Value "example.org" -Encoding UTF8
        Write-OpenPathAppControlClassroomState -OpenPathRoot $script:Root -DesiredState class -ListHash ""

        $null = Invoke-OpenPathAppGraceCycle -OpenPathRoot $script:Root -NowUtc $t1

        $entries = @((Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root).entries)
        @($entries | ForEach-Object { [int]$_.processId }) | Should -Be @(3688)
        (ConvertTo-OpenPathAppGraceUtc -Value $entries[0].deadlineUtc) | Should -Be $t1.AddSeconds(120)
        $script:TaskkillCalls.Count | Should -Be 1
    }

    It "keeps the scanned class period when enforcement rewrites the ledger" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        Write-OpenPathAppControlClassroomState -OpenPathRoot $script:Root -DesiredState class -ListHash ""
        $period = [string](Read-OpenPathAppControlClassroomState -OpenPathRoot $script:Root).UpdatedAt
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 916 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime)
        )
        $null = Invoke-OpenPathAppGraceCycle -OpenPathRoot $script:Root -NowUtc $t0
        (Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root).classroomPeriod | Should -Be $period

        $script:TaskkillExitCode = 1
        $null = Invoke-OpenPathAppGraceCycle -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(121)

        $ledger = Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root
        $ledger.classroomPeriod | Should -Be $period
        @($ledger.entries | ForEach-Object { [int]$_.processId }) | Should -Be @(916)
    }

    It "treats a reused PID with another creation time as mismatch and kills nothing" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $process = New-TestProcess -ProcessId 555 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime
        $script:CimProcesses = @($process)
        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 555 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $t0.AddMinutes(5).UtcDateTime)
        )

        $outcomes = @(Invoke-OpenPathAppGraceEnforcement -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(121))

        @($outcomes)[0].Outcome | Should -Be "mismatch"
        $script:TaskkillCalls.Count | Should -Be 0

        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 555 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student2 -CreationDate $t0.UtcDateTime)
        )
        Stop-OpenPathRestrictedProcessTree -ProcessId 555 -ExpectedCreationTicks $t0.UtcDateTime.Ticks -ExpectedUserSid $script:Student1 |
            Should -Be "mismatch"
        $script:TaskkillCalls.Count | Should -Be 0

        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 555 -Path "C:\Users\alumno\Code.exe" -UserSid "S-1-5-21-9999-1" -CreationDate $t0.UtcDateTime)
        )
        Stop-OpenPathRestrictedProcessTree -ProcessId 555 -ExpectedCreationTicks $t0.UtcDateTime.Ticks -ExpectedUserSid $script:Student1 |
            Should -Be "mismatch"
        $script:TaskkillCalls.Count | Should -Be 0
    }

    It "stops all expired entries with one full process listing" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $processes = @()
        for ($i = 0; $i -lt 8; $i++) {
            $processes += New-TestProcess -ProcessId (7000 + $i) -Path ("C:\Users\alumno\App$i.exe") -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1
        }
        $script:CimProcesses = $processes
        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120
        @((Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root).entries).Count | Should -Be 8
        $script:CimFullListings = 0
        $script:CimSingleReads = 0
        $script:TaskkillCalls.Clear()

        $outcomes = @(Invoke-OpenPathAppGraceEnforcement -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(121))

        $script:CimFullListings | Should -Be 1
        $script:CimSingleReads | Should -Be 8
        @($outcomes).Count | Should -Be 8
        @($outcomes | Where-Object { $_.Outcome -eq "stopped" }).Count | Should -Be 8
        $script:TaskkillCalls.Count | Should -Be 8
        @((Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root).entries).Count | Should -Be 0
    }

    It "reports gone without taskkill when the single process no longer exists" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @()

        $outcome = Stop-OpenPathRestrictedProcessTree -ProcessId 600 -ExpectedCreationTicks $t0.UtcDateTime.Ticks -ExpectedUserSid $script:Student1

        $outcome | Should -Be "gone"
        $script:TaskkillCalls.Count | Should -Be 0
        $script:CimFullListings | Should -Be 0
        $script:CimSingleReads | Should -Be 1
    }

    It "reports failed without taskkill when reading the single process fails" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimSingleErrors[601] = "CIM read failed"

        $outcome = Stop-OpenPathRestrictedProcessTree -ProcessId 601 -ExpectedCreationTicks $t0.UtcDateTime.Ticks -ExpectedUserSid $script:Student1

        $outcome | Should -Be "failed"
        $script:TaskkillCalls.Count | Should -Be 0
        $script:CimFullListings | Should -Be 0
        $script:CimSingleReads | Should -Be 1
    }

    It "reports failed without taskkill when the process owner cannot be read" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(New-TestProcess -ProcessId 602 -Path "C:\Users\alumno\Code.exe" -UserSid "" -CreationDate $t0.UtcDateTime)

        $outcome = Stop-OpenPathRestrictedProcessTree -ProcessId 602 -ExpectedCreationTicks $t0.UtcDateTime.Ticks -ExpectedUserSid $script:Student1

        $outcome | Should -Be "failed"
        $script:TaskkillCalls.Count | Should -Be 0
        $script:CimFullListings | Should -Be 0
        $script:CimSingleReads | Should -Be 1
    }

    It "reports mismatch without taskkill when the single process has another creation time or SID" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(New-TestProcess -ProcessId 603 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $t0.AddMinutes(1).UtcDateTime)

        (Stop-OpenPathRestrictedProcessTree -ProcessId 603 -ExpectedCreationTicks $t0.UtcDateTime.Ticks -ExpectedUserSid $script:Student1) | Should -Be "mismatch"

        $script:CimProcesses = @(New-TestProcess -ProcessId 604 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student2 -CreationDate $t0.UtcDateTime)

        (Stop-OpenPathRestrictedProcessTree -ProcessId 604 -ExpectedCreationTicks $t0.UtcDateTime.Ticks -ExpectedUserSid $script:Student1) | Should -Be "mismatch"
        $script:TaskkillCalls.Count | Should -Be 0
        $script:CimFullListings | Should -Be 0
        $script:CimSingleReads | Should -Be 2
    }

    It "returns gone after taskkill exit 1 when the process no longer exists" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(New-TestProcess -ProcessId 605 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime)
        $script:TaskkillExitCode = 1
        $script:OnTaskkill = { param($Arguments) $script:CimSingleProcesses[605] = $null }

        $outcome = Stop-OpenPathRestrictedProcessTree -ProcessId 605 -ExpectedCreationTicks $t0.UtcDateTime.Ticks -ExpectedUserSid $script:Student1

        $outcome | Should -Be "gone"
        $script:TaskkillCalls.Count | Should -Be 1
        $script:CimSingleReads | Should -Be 2
    }

    It "returns gone after taskkill exit 1 when the PID now belongs to another process" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(New-TestProcess -ProcessId 607 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime)
        $script:TaskkillExitCode = 1
        $script:OnTaskkill = {
            param($Arguments)
            $script:CimSingleProcesses[607] = New-TestProcess -ProcessId 607 -Path "C:\Users\alumno\Other.exe" -UserSid $script:Student1 -CreationDate $t0.AddMinutes(1).UtcDateTime
        }

        $outcome = Stop-OpenPathRestrictedProcessTree -ProcessId 607 -ExpectedCreationTicks $t0.UtcDateTime.Ticks -ExpectedUserSid $script:Student1

        $outcome | Should -Be "gone"
        $script:TaskkillCalls.Count | Should -Be 1
        $script:CimSingleReads | Should -Be 2
    }

    It "returns failed after taskkill exit 1 when the same process is still running" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(New-TestProcess -ProcessId 606 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime)
        $script:TaskkillExitCode = 1

        $outcome = Stop-OpenPathRestrictedProcessTree -ProcessId 606 -ExpectedCreationTicks $t0.UtcDateTime.Ticks -ExpectedUserSid $script:Student1

        $outcome | Should -Be "failed"
        $script:TaskkillCalls.Count | Should -Be 1
        $script:CimSingleReads | Should -Be 2
    }

    It "handles taskkill stderr under caller ErrorActionPreference Stop (<Case>)" -TestCases @(
        @{ Case = "exit 128"; ExitCode = 128; Disappears = $false; Expected = "gone" }
        @{ Case = "exit 1 and process gone"; ExitCode = 1; Disappears = $true; Expected = "gone" }
        @{ Case = "exit 1 and process remains"; ExitCode = 1; Disappears = $false; Expected = "failed" }
        @{ Case = "exit 0 with stderr"; ExitCode = 0; Disappears = $false; Expected = "stopped" }
    ) {
        param($Case, $ExitCode, $Disappears, $Expected)
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(New-TestProcess -ProcessId 612 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime)
        $script:TaskkillExitCode = $ExitCode
        $script:TaskkillError = "Access is denied."
        if ($Disappears) {
            $script:OnTaskkill = { param($Arguments) $script:CimSingleProcesses[612] = $null }
        }
        $previousPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = "Stop"
            $outcome = Stop-OpenPathRestrictedProcessTree -ProcessId 612 -ExpectedCreationTicks $t0.UtcDateTime.Ticks -ExpectedUserSid $script:Student1
            $ErrorActionPreference | Should -Be "Stop"
        }
        finally {
            $ErrorActionPreference = $previousPreference
        }

        $outcome | Should -Be $Expected
        $script:TaskkillCalls.Count | Should -Be 1
    }

    It "regraces an entry overdue by more than 300 seconds without closing it" {
        $now = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $process = New-TestProcess -ProcessId 888 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $now.UtcDateTime
        $script:CimProcesses = @($process)
        $deadline = $now.AddSeconds(-400)
        $ledger = [pscustomobject]@{
            schemaVersion = 1
            desiredState  = "class"
            classroomListHash = ""
            featureActive = $true
            updatedAt     = $now.ToString("o")
            entries       = @(
                [pscustomobject]@{
                    processId            = 888
                    creationDateUtcTicks = $now.UtcDateTime.Ticks
                    userSid              = $script:Student1
                    imagePath            = $process.ExecutablePath
                    publisherName        = "O=EXAMPLE"
                    productName          = "CODE"
                    requestable          = $true
                    deadlineUtc          = $deadline.ToString("o")
                }
            )
        }
        $ledgerPath = Get-OpenPathAppGraceLedgerPath -OpenPathRoot $script:Root
        [System.IO.File]::WriteAllText($ledgerPath, ($ledger | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))

        $outcomes = @(Invoke-OpenPathAppGraceEnforcement -OpenPathRoot $script:Root -NowUtc $now)

        @($outcomes)[0].Outcome | Should -Be "regraced"
        $script:TaskkillCalls.Count | Should -Be 0
        $saved = Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root
        $entry = @($saved.entries)[0]
        ([DateTimeOffset]::Parse([string]$entry.deadlineUtc, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)) - $now).TotalSeconds | Should -Be 120
    }

    It "passes only /PID n /T /F to taskkill and records stopped" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $process = New-TestProcess -ProcessId 321 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime
        $script:CimProcesses = @($process)
        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        $outcomes = @(Invoke-OpenPathAppGraceEnforcement -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(121))

        @($outcomes)[0].Outcome | Should -Be "stopped"
        $script:TaskkillCalls.Count | Should -Be 1
        $script:TaskkillCalls[0] | Should -Match "/PID\s+321"
        $script:TaskkillCalls[0] | Should -Match "/T"
        $script:TaskkillCalls[0] | Should -Match "/F"
        $script:TaskkillCalls[0] | Should -Not -Match "/IM"
    }

    It "uses Test-AppLockerPolicy once per unique path and SID pair" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $sharedPath = "C:\Users\alumno\Code.exe"
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 10 -Path $sharedPath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime),
            (New-TestProcess -ProcessId 11 -Path $sharedPath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime),
            (New-TestProcess -ProcessId 12 -Path $sharedPath -UserSid $script:Student2 -CreationDate $t0.UtcDateTime)
        )

        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        $script:PolicyCalls.Count | Should -Be 2
        @($script:PolicyCalls | Select-Object -Unique).Count | Should -Be 2
    }

    It "marks Chrome as not requestable and unsigned files as not requestable" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 20 -Path "C:\Users\alumno\AppData\Local\Google\Chrome\Application\Chrome.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime),
            (New-TestProcess -ProcessId 21 -Path "C:\Users\alumno\Downloads\unsigned.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime)
        )
        function global:Get-AppLockerFileInformation {
            param($Path, $ErrorAction)
            if ((Get-OpenPathAppGraceFileName -Path ([string]$Path)) -eq "Chrome.exe") {
                return [pscustomobject]@{ Publisher = [pscustomobject]@{ PublisherName = "O=GOOGLE LLC"; ProductName = "GOOGLE CHROME" } }
            }
            return [pscustomobject]@{ Publisher = "-" }
        }

        $ledger = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        $chrome = @($ledger.entries | Where-Object { $_.processId -eq 20 })[0]
        $unsigned = @($ledger.entries | Where-Object { $_.processId -eq 21 })[0]
        $chrome.requestable | Should -BeFalse
        $unsigned.requestable | Should -BeFalse
    }

    It "arms and disables the single AppGrace trigger" {
        $deadline = [DateTimeOffset]::Parse("2026-12-18T10:02:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $now = $deadline.AddSeconds(-120)

        Set-OpenPathAppGraceTrigger -NextDeadlineUtc $deadline -NowUtc $now
        $script:SetTaskCalls.Count | Should -Be 1
        $script:SetTaskCalls[0].TaskName | Should -Be "OpenPath-AppGrace"
        $script:SetTaskCalls[0].Trigger.At.ToUniversalTime() | Should -Be $deadline.UtcDateTime

        Set-OpenPathAppGraceTrigger -Disable -NowUtc $now
        $script:SetTaskCalls.Count | Should -Be 2
        $script:SetTaskCalls[1].TaskName | Should -Be "OpenPath-AppGrace"
        $script:SetTaskCalls[1].Trigger.Enabled | Should -BeFalse
    }

    It "arms a trigger at least ten seconds ahead when the requested time is earlier than that (<Case>)" -TestCases @(
        @{ Case = "in the past"; Seconds = -30 }
        @{ Case = "less than ten seconds ahead"; Seconds = 5 }
    ) {
        param($Case, $Seconds)
        $now = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))

        Set-OpenPathAppGraceTrigger -NextDeadlineUtc $now.AddSeconds($Seconds) -NowUtc $now

        $script:SetTaskCalls.Count | Should -Be 1
        $script:SetTaskCalls[0].Trigger.At.ToUniversalTime() | Should -Be $now.AddSeconds(10).UtcDateTime
    }

    It "keeps a requested trigger time that is more than ten seconds ahead" {
        $now = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $deadline = $now.AddSeconds(120)

        Set-OpenPathAppGraceTrigger -NextDeadlineUtc $deadline -NowUtc $now

        $script:SetTaskCalls.Count | Should -Be 1
        $script:SetTaskCalls[0].Trigger.At.ToUniversalTime() | Should -Be $deadline.UtcDateTime
    }

    It "keeps a failed entry in the ledger and arms the next trigger in the future" {
        $now = [DateTimeOffset]::UtcNow
        $process = New-TestProcess -ProcessId 444 -Path "C:\Users\alumno\Code.exe" -UserSid $script:Student1 -CreationDate $now.UtcDateTime -SessionId 1
        $script:CimProcesses = @($process)
        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $now.AddSeconds(-125) -GraceSeconds 120
        $script:TaskkillExitCode = 1

        $outcomes = @(Invoke-OpenPathAppGraceEnforcement -OpenPathRoot $script:Root -NowUtc $now)

        @($outcomes | Where-Object { [int]$_.ProcessId -eq 444 })[0].Outcome | Should -Be "failed"
        @((Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root).entries).Count | Should -Be 1
        $script:SetTaskCalls.Clear()
        Update-OpenPathAppGraceTriggerFromLedger -OpenPathRoot $script:Root | Out-Null
        $script:SetTaskCalls.Count | Should -Be 1
        $script:SetTaskCalls[0].Trigger.Enabled | Should -BeTrue
        $script:SetTaskCalls[0].Trigger.At.ToUniversalTime() | Should -BeGreaterThan ([DateTime]::UtcNow)
    }

    It "starts OpenPath-AppGrace only when the cycle reconcile hardened or froze a non-empty ledger" {
        $updateContent = Get-Content -LiteralPath (Join-Path $script:WindowsRoot "lib\Update.Runtime.psm1") -Raw
        $updateContent | Should -Match "Invoke-OpenPathUpdateAppGraceTrigger"
        $updateContent | Should -Match "Start-ScheduledTask -TaskName \`$taskName"
        $updateContent | Should -Match "Hardened"
        $updateContent | Should -Match "Test-OpenPathAppGraceLedgerNonEmpty"

        $script:StartedTasks = [System.Collections.Generic.List[string]]::new()
        function global:Start-ScheduledTask { param($TaskName, $ErrorAction) $script:StartedTasks.Add([string]$TaskName) }
        Import-Module (Join-Path $script:WindowsRoot "lib\Update.Runtime.psm1") -Force -Global
        Initialize-OpenPathUpdateRuntimeSession -OpenPathRoot $script:WindowsRoot

        $hardened = [pscustomobject]@{ Changed = $true; DesiredState = "class"; Applied = $true; Hardened = $true }
        Invoke-OpenPathUpdateAppGraceTrigger -ReconcileResult $hardened -OpenPathRoot $script:Root | Should -BeTrue
        $script:StartedTasks | Should -Contain "OpenPath-AppGrace"

        $script:StartedTasks.Clear()
        $noChange = [pscustomobject]@{ Changed = $false; DesiredState = "class"; Applied = $false; Hardened = $false }
        Invoke-OpenPathUpdateAppGraceTrigger -ReconcileResult $noChange -OpenPathRoot $script:Root | Should -BeFalse
        $script:StartedTasks.Count | Should -Be 0

        $freeWithoutLedger = [pscustomobject]@{ Changed = $true; DesiredState = "free"; Applied = $true; Hardened = $false }
        Invoke-OpenPathUpdateAppGraceTrigger -ReconcileResult $freeWithoutLedger -OpenPathRoot $script:Root | Should -BeFalse
        $script:StartedTasks.Count | Should -Be 0
    }

    It "runs the watchdog enforcement backup only when an entry is more than 60 seconds overdue" {
        . (Join-Path $script:InternalPath "Watchdog.Runtime.ps1")
        $now = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:EnforcementCalls = 0
        Mock Invoke-OpenPathAppGraceEnforcement {
            param($OpenPathRoot, $NowUtc)
            $script:EnforcementCalls++
            return @()
        }
        $ledgerPath = Get-OpenPathAppGraceLedgerPath -OpenPathRoot $script:Root
        $makeLedger = {
            param($Deadline)
            $ledger = [pscustomobject]@{
                schemaVersion = 1
                desiredState = "class"
                classroomListHash = ""
                featureActive = $true
                updatedAt = $now.ToString("o")
                entries = @([pscustomobject]@{
                        processId = 44
                        creationDateUtcTicks = $now.UtcDateTime.Ticks
                        userSid = $script:Student1
                        imagePath = "C:\Users\alumno\Code.exe"
                        publisherName = "O=EXAMPLE"
                        productName = "CODE"
                        requestable = $true
                        deadlineUtc = $Deadline.ToString("o")
                    })
            }
            [System.IO.File]::WriteAllText($ledgerPath, ($ledger | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))
        }

        if (-not (Get-Command Enter-OpenPathAppControlTransaction -ErrorAction SilentlyContinue)) {
            function global:Enter-OpenPathAppControlTransaction { param($OpenPathRoot, $TimeoutMilliseconds) }
        }
        if (-not (Get-Command Exit-OpenPathAppControlTransaction -ErrorAction SilentlyContinue)) {
            function global:Exit-OpenPathAppControlTransaction { param($Lock) }
        }
        $script:LockAcquired = $true
        $script:LockEnters = 0
        $script:LockExits = 0
        Mock Enter-OpenPathAppControlTransaction {
            $script:LockEnters++
            [pscustomobject]@{ Acquired = $script:LockAcquired; ReasonCode = $(if ($script:LockAcquired) { $null } else { 'appcontrol_transaction_busy' }) }
        }
        Mock Exit-OpenPathAppControlTransaction { $script:LockExits++ }

        & $makeLedger ($now.AddSeconds(-30))
        $null = Invoke-OpenPathWatchdogAppGraceStage -OpenPathRoot $script:Root -NowUtc $now
        $script:EnforcementCalls | Should -Be 0
        $script:LockEnters | Should -Be 0

        & $makeLedger ($now.AddSeconds(-120))
        $null = Invoke-OpenPathWatchdogAppGraceStage -OpenPathRoot $script:Root -NowUtc $now
        $script:EnforcementCalls | Should -Be 1
        $script:LockEnters | Should -Be 1
        $script:LockExits | Should -Be 1

        $script:LockAcquired = $false
        $null = Invoke-OpenPathWatchdogAppGraceStage -OpenPathRoot $script:Root -NowUtc $now
        $script:EnforcementCalls | Should -Be 1 -Because 'a busy AppControl lock defers the backup to the next watchdog run'
        $script:LockExits | Should -Be 1
    }

    Context "Grace task entry point" {
        BeforeAll {
            if (-not (Get-Command Enter-OpenPathAppControlTransaction -ErrorAction SilentlyContinue)) {
                function global:Enter-OpenPathAppControlTransaction { param($OpenPathRoot, $TimeoutMilliseconds) }
            }
            if (-not (Get-Command Exit-OpenPathAppControlTransaction -ErrorAction SilentlyContinue)) {
                function global:Exit-OpenPathAppControlTransaction { param($Lock) }
            }
        }

        BeforeEach {
            $script:LockAcquired = $true
            $script:LockExits = 0
            $script:Logged = [System.Collections.Generic.List[object]]::new()
            Mock Enter-OpenPathAppControlTransaction {
                [pscustomobject]@{ Acquired = $script:LockAcquired; ReasonCode = $(if ($script:LockAcquired) { $null } else { 'appcontrol_transaction_busy' }) }
            }
            Mock Exit-OpenPathAppControlTransaction { $script:LockExits++ }
            Mock Write-OpenPathLog { $script:Logged.Add([pscustomobject]@{ Message = [string]$Message; Level = [string]$Level }) }
        }

        It "logs a failed grace cycle to openpath.log and returns a failure exit code" {
            # Lab: a failing grace script left nothing in openpath.log, only the task's exit code.
            Mock Invoke-OpenPathAppGraceCycle { throw 'Access is denied' }

            $code = Invoke-OpenPathAppGraceTask -OpenPathRoot $script:Root

            $code | Should -Be 1
            $errors = @($script:Logged | Where-Object { $_.Level -eq 'ERROR' })
            $errors.Count | Should -Be 1
            $errors[0].Message | Should -Match '^App grace task failed: Access is denied'
            $script:LockExits | Should -Be 1
        }

        It "logs a lock that cannot be taken as a failure" {
            Mock Enter-OpenPathAppControlTransaction { throw 'mutex abandoned' }
            Mock Invoke-OpenPathAppGraceCycle { }

            Invoke-OpenPathAppGraceTask -OpenPathRoot $script:Root | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' -and $_.Message -match 'mutex abandoned' }).Count | Should -Be 1
            Should -Invoke Invoke-OpenPathAppGraceCycle -Times 0
        }

        It "skips with a warning and exit 0 while the lock is busy, and returns 0 after a clean cycle" {
            Mock Invoke-OpenPathAppGraceCycle { }
            $script:LockAcquired = $false
            Invoke-OpenPathAppGraceTask -OpenPathRoot $script:Root | Should -Be 0
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -match 'appcontrol_transaction_busy' }).Count | Should -Be 1
            Should -Invoke Invoke-OpenPathAppGraceCycle -Times 0

            $script:LockAcquired = $true
            Invoke-OpenPathAppGraceTask -OpenPathRoot $script:Root | Should -Be 0
            Should -Invoke Invoke-OpenPathAppGraceCycle -Times 1
            $script:LockExits | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' }).Count | Should -Be 0
        }
    }

    It "does not close any program and reports appcontrol_running_apps_not_closed without Test-AppLockerPolicy" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 515 -Path "C:\Users\alumno\Downloads\portable.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime)
        )
        $logs = [System.Collections.Generic.List[string]]::new()
        Mock Write-OpenPathLog { param($Message, $Level) [void]$logs.Add([string]$Message) }
        # Removing the stub is not enough on Windows, where the real cmdlet still resolves.
        Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'Test-AppLockerPolicy' }

        $ledger = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 60
        @($ledger.entries).Count | Should -Be 0
        $null = Invoke-OpenPathAppGraceEnforcement -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(120)
        $script:TaskkillCalls.Count | Should -Be 0
        $script:PolicyCalls.Count | Should -Be 0
        @($logs | Where-Object { $_ -match 'appcontrol_running_apps_not_closed' }).Count | Should -BeGreaterThan 0
    }

    It "evaluates the MDM policy instead of the effective GPO policy in the MDM channel" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $allowedPath = "C:\Program Files\Allowed\app.exe"
        $script:AllowedPaths = @($allowedPath)
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 808 -Path $allowedPath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime)
        )
        Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
        Mock Get-OpenPathMdmAppLockerPolicyXml { return '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled" /></AppLockerPolicy>' }
        Mock Get-AppLockerPolicy { throw 'GPO effective policy must not be read in the MDM channel' }

        $ledger = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 60

        @($ledger.entries).Count | Should -Be 0
        Should -Invoke Get-AppLockerPolicy -Times 0 -Exactly
    }

    It "gets publisher and product from file signature metadata when Get-AppLockerFileInformation is unavailable" {
        Mock Get-OpenPathAppGraceFileVersionInfo {
            [pscustomobject]@{ ProductName = 'Example App'; FileDescription = 'Example App' }
        }
        Mock Get-AuthenticodeSignature {
            [pscustomobject]@{
                Status = 'Valid'
                SignerCertificate = [pscustomobject]@{ Subject = 'CN=Example Corp, O=Example Corp, L=Madrid, S=Madrid, C=ES' }
            }
        }
        $savedFileInfo = Get-Command -Name Get-AppLockerFileInformation -ErrorAction SilentlyContinue
        try {
            Remove-Item Function:\Get-AppLockerFileInformation -ErrorAction SilentlyContinue

            $identity = Get-OpenPathAppGraceFileIdentity -Path 'C:\Users\alumno\Downloads\example.exe'

            $identity.publisherName | Should -Be 'O=Example Corp, L=Madrid, S=Madrid, C=ES'
            $identity.productName | Should -Be 'Example App'
            $identity.requestable | Should -BeTrue
        }
        finally {
            if ($savedFileInfo) {
                function global:Get-AppLockerFileInformation { param($Path, $ErrorAction) }
            }
        }
    }

    It "drops an app approved during the countdown from the ledger and the student file, keeping the other deadline" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $codePath = "C:/Users/alumno/Code.exe"
        $toolPath = "C:/Users/alumno/Downloads/tool.exe"
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 101 -Path $codePath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 2),
            (New-TestProcess -ProcessId 102 -Path $toolPath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 2)
        )
        $first = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120
        $firstTool = @($first.entries | Where-Object { $_.processId -eq 102 })[0]
        $toolDeadline = [string]$firstTool.deadlineUtc
        $script:SessionMessages.Clear()

        $script:EffectivePolicyXml = $script:ActiveExePolicyXml
        $script:AllowedPaths = @($codePath)
        $second = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(60) -GraceSeconds 120

        @($second.entries).Count | Should -Be 1
        @($second.entries)[0].processId | Should -Be 102
        [string]@($second.entries)[0].deadlineUtc | Should -Be $toolDeadline
        @($script:SessionMessages).Count | Should -Be 0

        $saved = Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root
        @($saved.entries).Count | Should -Be 1
        @($saved.entries)[0].processId | Should -Be 102

        $graceDir = Get-OpenPathCapabilityStoragePath -Name StudentAppGraceRoot -OpenPathRoot $script:Root
        $sidState = Get-Content -LiteralPath (Join-Path $graceDir ($script:Student1 + ".json")) -Raw -Encoding UTF8 | ConvertFrom-Json
        @($sidState.entries).Count | Should -Be 1
        @($sidState.entries)[0].productName | Should -Not -Be "VISUAL STUDIO CODE"
        @($sidState.entries)[0].imageName | Should -Be "tool.exe"
    }

    It "keeps an approved app in the ledger when it was opened from a denied folder" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $codePath = "C:/Users/alumno/Downloads/Code.exe"
        $process = New-TestProcess -ProcessId 202 -Path $codePath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 2
        $script:CimProcesses = @($process)
        $first = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120
        $deadline = [string]@($first.entries)[0].deadlineUtc

        $script:EffectivePolicyXml = $script:ActiveExePolicyXml
        $script:AllowedPaths = @()
        $second = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(60) -GraceSeconds 120

        @($second.entries).Count | Should -Be 1
        @($second.entries)[0].processId | Should -Be 202
        [string]@($second.entries)[0].deadlineUtc | Should -Be $deadline
        $script:PolicyCalls | Should -Contain ($codePath + "|" + $script:Student1)
    }

    It "keeps an existing entry when the policy cannot decide on executables: <Scenario>" -TestCases @(
        @{ Scenario = "empty policy"; PolicyXml = '<AppLockerPolicy Version="1" />' },
        @{ Scenario = "not XML"; PolicyXml = 'not xml at all' },
        @{ Scenario = "only Script rules"; PolicyXml = '<AppLockerPolicy Version="1"><RuleCollection Type="Script" EnforcementMode="Enabled"><FilePathRule Path="*\*" /></RuleCollection></AppLockerPolicy>' },
        @{ Scenario = "Exe NotConfigured"; PolicyXml = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="NotConfigured"><FilePathRule Path="*\*" /></RuleCollection></AppLockerPolicy>' },
        @{ Scenario = "Exe without rules"; PolicyXml = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled" /></AppLockerPolicy>' },
        @{ Scenario = "another root"; PolicyXml = '<OtherPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Path="*\*" /></RuleCollection></OtherPolicy>' }
    ) {
        param($Scenario, $PolicyXml)

        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $codePath = "C:/Users/alumno/Code.exe"
        $script:CimProcesses = @(New-TestProcess -ProcessId 303 -Path $codePath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 2)
        $first = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120
        $deadline = [string]@($first.entries)[0].deadlineUtc

        $script:EffectivePolicyXml = $PolicyXml
        $script:AllowedPaths = @($codePath)
        $script:PolicyCalls.Clear()
        $second = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(60) -GraceSeconds 120

        @($second.entries).Count | Should -Be 1
        @($second.entries)[0].processId | Should -Be 303
        [string]@($second.entries)[0].deadlineUtc | Should -Be $deadline
        @($script:PolicyCalls).Count | Should -Be 0 -Because "the policy cannot decide on executables: $Scenario"
    }

    It "re-evaluates an existing entry with its saved path when the process no longer shows one" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $codePath = "C:/Users/alumno/Code.exe"
        $script:CimProcesses = @(New-TestProcess -ProcessId 404 -Path $codePath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 2)
        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        $script:CimProcesses = @(New-TestProcess -ProcessId 404 -Path "" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 2)
        $script:EffectivePolicyXml = $script:ActiveExePolicyXml
        $script:AllowedPaths = @($codePath)
        $second = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(30) -GraceSeconds 120

        @($second.entries).Count | Should -Be 0
        @((Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root).entries).Count | Should -Be 0
    }

    It "drops an app approved in config.json through the real grace cycle before its deadline without taskkill" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        Write-OpenPathAppControlClassroomState -OpenPathRoot $script:Root -DesiredState class -ListHash ""
        $codePath = "C:/Users/alumno/Code.exe"
        $script:CimProcesses = @(New-TestProcess -ProcessId 505 -Path $codePath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 2)
        $null = Invoke-OpenPathAppGraceCycle -OpenPathRoot $script:Root -NowUtc $t0
        $entries = @((Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root).entries)
        @($entries).Count | Should -Be 1
        (ConvertTo-OpenPathAppGraceUtc -Value ([string]$entries[0].deadlineUtc)) | Should -Be $t0.AddSeconds(120)

        $script:Config.classroomAppControl.approvedApplications = @(
            [pscustomobject]@{
                publisherName = "O=EXAMPLE EDITOR LTD, L=CITY, C=US"
                productName   = "EXAMPLE EDITOR"
            }
        )
        & $script:WriteConfig
        $script:EffectivePolicyXml = $script:ActiveExePolicyXml
        $script:AllowedPaths = @($codePath)
        $null = Invoke-OpenPathAppGraceCycle -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(60)

        @((Read-OpenPathAppGraceLedger -OpenPathRoot $script:Root).entries).Count | Should -Be 0
        $script:TaskkillCalls.Count | Should -Be 0
    }

    It "does not send a reserve notice when the tray icon runs in the student's session" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $appPath = "C:/Users/alumno/Code.exe"
        $trayPath = "$($script:Root)/tray/OpenPath-Tray-1A2B3C4D.exe"
        $script:AllowedPaths = @($trayPath)
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 601 -Path $appPath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 3),
            (New-TestProcess -ProcessId 602 -Path $trayPath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 3)
        )

        $ledger = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        @($ledger.entries).Count | Should -Be 1
        @($script:SessionMessages).Count | Should -Be 0
    }

    It "sends one reserve notice to the right session with the grace time minus ten seconds" {
        $previousCulture = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::new("en")
            $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
            $appPath = "C:/Users/alumno/Code.exe"
            $script:CimProcesses = @(New-TestProcess -ProcessId 603 -Path $appPath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 3)

            $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

            @($script:SessionMessages).Count | Should -Be 1
            $script:SessionMessages[0].SessionId | Should -Be 3
            $script:SessionMessages[0].TimeoutSeconds | Should -Be 110
            $script:SessionMessages[0].Message | Should -Be "Save your work. In 2 minutes these apps will close because they are not allowed during class: VISUAL STUDIO CODE."
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = $previousCulture
        }
    }

    It "shows one name for several processes of the same program" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $appPath = "C:/Users/alumno/Code.exe"
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 611 -Path $appPath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1),
            (New-TestProcess -ProcessId 612 -Path $appPath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1)
        )

        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        @($script:SessionMessages).Count | Should -Be 1
        ([regex]::Matches([string]$script:SessionMessages[0].Message, [regex]::Escape("VISUAL STUDIO CODE"))).Count | Should -Be 1
    }

    It "lists five names and counts the rest in Spanish for seven programs" {
        $previousCulture = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::new("es")
            $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
            $processes = @()
            for ($index = 0; $index -lt 7; $index++) {
                $letter = [string][char](65 + $index)
                $processes += New-TestProcess -ProcessId (620 + $index) -Path "C:/Apps/$letter.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1
            }
            $script:CimProcesses = $processes

            $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

            @($script:SessionMessages).Count | Should -Be 1
            $expected = "Guarda tu trabajo. Dentro de 2 minutos se cerrar" + [char]0xE1 + "n estas aplicaciones, que no est" + [char]0xE1 + "n permitidas en clase: A, B, C, D, E y 2 m" + [char]0xE1 + "s."
            [string]$script:SessionMessages[0].Message | Should -Be $expected
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = $previousCulture
        }
    }

    It "notifies only new apps in a second batch and stays quiet on a rescan without new entries" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $alpha = New-TestProcess -ProcessId 701 -Path "C:/Apps/alpha.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1
        $script:CimProcesses = @($alpha)

        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120
        @($script:SessionMessages).Count | Should -Be 1
        [string]$script:SessionMessages[0].Message | Should -Match "ALPHA"
        [string]$script:SessionMessages[0].Message | Should -Not -Match "BETA"

        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(30) -GraceSeconds 120
        @($script:SessionMessages).Count | Should -Be 1

        $beta = New-TestProcess -ProcessId 702 -Path "C:/Apps/beta.exe" -UserSid $script:Student1 -CreationDate $t0.AddSeconds(60).UtcDateTime -SessionId 1
        $script:CimProcesses = @($alpha, $beta)
        $ledger = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(60) -GraceSeconds 120

        @($script:SessionMessages).Count | Should -Be 2
        [string]$script:SessionMessages[1].Message | Should -Match "BETA"
        [string]$script:SessionMessages[1].Message | Should -Not -Match "ALPHA"
        @($ledger.entries | ForEach-Object { [int]$_.processId } | Sort-Object) | Should -Be @(701, 702)
    }

    It "writes the app closing notice in Spanish or English and falls back to English" {
        $spanish = Get-OpenPathAppGraceClosingNotice -Names @("Alpha", "Beta") -Language "es"
        $spanish | Should -Be ("Guarda tu trabajo. Dentro de 2 minutos se cerrar" + [char]0xE1 + "n estas aplicaciones, que no est" + [char]0xE1 + "n permitidas en clase: Alpha, Beta.")
        $english = Get-OpenPathAppGraceClosingNotice -Names @("Alpha", "Beta") -Language "en"
        $english | Should -Be "Save your work. In 2 minutes these apps will close because they are not allowed during class: Alpha, Beta."
        $french = Get-OpenPathAppGraceClosingNotice -Names @("Alpha") -Language "fr"
        $french | Should -Be "Save your work. In 2 minutes these apps will close because they are not allowed during class: Alpha."
    }

    It "keeps a tricky app name literal, on one line and no longer than 60 characters in the notice" {
        $weird = 'Tool\u0041{0}' + [char]10 + '  tail'
        $notice = Get-OpenPathAppGraceClosingNotice -Names @($weird) -Language "en"
        $notice | Should -Match 'Tool\\u0041\{0\} tail'
        $notice.Contains("`n") | Should -BeFalse
        $notice | Should -Not -Match 'ToolA'

        $longNotice = Get-OpenPathAppGraceClosingNotice -Names @(('x' * 70)) -Language "en"
        $longNotice | Should -Match (('x' * 60) + '\.$')
        $longNotice | Should -Not -Match ('x' * 61)

        $emoji = [char]::ConvertFromUtf32(0x1F600)
        $prefix = "Save your work. In 2 minutes these apps will close because they are not allowed during class: "
        $emojiNotice = Get-OpenPathAppGraceClosingNotice -Names @(('a' * 59) + $emoji) -Language "en"
        $emojiNotice | Should -Be ($prefix + ('a' * 59) + '.')
        $spaceNotice = Get-OpenPathAppGraceClosingNotice -Names @(('a' * 58) + ' ' + $emoji) -Language "en"
        $spaceNotice | Should -Be ($prefix + ('a' * 58) + '.')
    }

    It "omits blank names from the closing notice" {
        $notice = Get-OpenPathAppGraceClosingNotice -Names @('Alpha', '   ', '', $null, 'Beta') -Language 'en'
        $notice | Should -Be "Save your work. In 2 minutes these apps will close because they are not allowed during class: Alpha, Beta."
    }

    It "deduplicates notice names after cleaning them" {
        $previousCulture = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::new('en')
            $entries = @(
                [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName 'Mi  App' -Key 'a' },
                [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName 'Mi App' -Key 'b' }
            )
            Send-OpenPathAppGraceClosingNotices -OpenPathRoot $script:Root -NewEntries $entries -GraceSeconds 120

            @($script:SessionMessages).Count | Should -Be 1
            $message = [string]$script:SessionMessages[0].Message
            ([regex]::Matches($message, [regex]::Escape('Mi App'))).Count | Should -Be 1
            $message | Should -Be "Save your work. In 2 minutes these apps will close because they are not allowed during class: Mi App."
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = $previousCulture
        }
    }

    It "deduplicates notice names that share the first sixty characters" {
        $previousCulture = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::new('en')
            $prefix = 'A' * 60
            $entries = @(
                [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName ($prefix + 'X') -Key 'a' },
                [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName ($prefix + 'Y') -Key 'b' }
            )
            Send-OpenPathAppGraceClosingNotices -OpenPathRoot $script:Root -NewEntries $entries -GraceSeconds 120

            @($script:SessionMessages).Count | Should -Be 1
            $message = [string]$script:SessionMessages[0].Message
            ([regex]::Matches($message, [regex]::Escape($prefix))).Count | Should -Be 1
            $message | Should -Be "Save your work. In 2 minutes these apps will close because they are not allowed during class: $prefix."
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = $previousCulture
        }
    }

    It "omits blank names without leaving an empty slot or counting them in more" {
        $previousCulture = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::new('en')
            $entries = @(
                [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName 'App A' -Key 'a' },
                [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName 'App B' -Key 'b' },
                [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName 'App C' -Key 'c' },
                [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName 'App D' -Key 'd' },
                [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName 'App E' -Key 'e' },
                [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName 'App F' -Key 'f' },
                [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName '   ' -Key 'blank' }
            )
            Send-OpenPathAppGraceClosingNotices -OpenPathRoot $script:Root -NewEntries $entries -GraceSeconds 120

            @($script:SessionMessages).Count | Should -Be 1
            $message = [string]$script:SessionMessages[0].Message
            $message | Should -Be "Save your work. In 2 minutes these apps will close because they are not allowed during class: App A, App B, App C, App D, App E and 1 more."
            $message | Should -Not -Match ', ,'
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = $previousCulture
        }
    }

    It "does not send a notice when the only name is blank" {
        $entries = @(
            [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName '   ' -Key 'blank' }
        )

        Send-OpenPathAppGraceClosingNotices -OpenPathRoot $script:Root -NewEntries $entries -GraceSeconds 120

        @($script:SessionMessages).Count | Should -Be 0
    }

    It "uses the saved brand as the title of app grace closing notices" {
        $brandConfig = $script:Config | ConvertTo-Json -Depth 12 | ConvertFrom-Json
        $brandConfig | Add-Member -MemberType NoteProperty -Name 'brandName' -Value 'Example School' -Force
        [System.IO.File]::WriteAllText($script:ConfigPath, ($brandConfig | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))
        $entries = @(
            [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName 'Example App' -Key 'a' }
        )

        Send-OpenPathAppGraceClosingNotices -OpenPathRoot $script:Root -NewEntries $entries -GraceSeconds 120

        @($script:SessionMessages).Count | Should -Be 1
        $script:SessionMessages[0].Title | Should -BeExactly 'Example School'
        [string]$script:SessionMessages[0].Message | Should -Match 'Example App'
    }

    It "falls back to OpenPath as the title when the saved brand is missing or the config is unreadable" {
        $entries = @(
            [pscustomobject]@{ SessionId = 1; Entry = New-GraceNoticeEntry -DisplayName 'Example App' -Key 'a' }
        )

        [System.IO.File]::WriteAllText($script:ConfigPath, ($script:Config | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))
        Send-OpenPathAppGraceClosingNotices -OpenPathRoot $script:Root -NewEntries $entries -GraceSeconds 120
        @($script:SessionMessages).Count | Should -Be 1
        $script:SessionMessages[0].Title | Should -BeExactly 'OpenPath'

        $script:SessionMessages.Clear()
        [System.IO.File]::WriteAllText($script:ConfigPath, '{ not valid json', [System.Text.UTF8Encoding]::new($false))
        Send-OpenPathAppGraceClosingNotices -OpenPathRoot $script:Root -NewEntries $entries -GraceSeconds 120
        @($script:SessionMessages).Count | Should -Be 1
        $script:SessionMessages[0].Title | Should -BeExactly 'OpenPath'
        [string]$script:SessionMessages[0].Message | Should -Match 'Example App'
    }

    It "notifies only the session without a tray icon when two sessions have new apps" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $trayPath = "$($script:Root)/tray/OpenPath-Tray-1A2B3C4D.exe"
        $script:AllowedPaths = @($trayPath)
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 801 -Path "C:/Users/one/Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1),
            (New-TestProcess -ProcessId 802 -Path "C:/Users/two/notepad.exe" -UserSid $script:Student2 -CreationDate $t0.UtcDateTime -SessionId 2),
            (New-TestProcess -ProcessId 803 -Path $trayPath -UserSid $script:Student2 -CreationDate $t0.UtcDateTime -SessionId 2)
        )

        $ledger = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        @($ledger.entries).Count | Should -Be 2
        @($script:SessionMessages).Count | Should -Be 1
        $script:SessionMessages[0].SessionId | Should -Be 1
        [string]$script:SessionMessages[0].Message | Should -Match "VISUAL STUDIO CODE"
        [string]$script:SessionMessages[0].Message | Should -Not -Match "WINDOWS NOTEPAD"
    }

    It "does not count another student's tray icon in the same session" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $trayPath = "$($script:Root)/tray/OpenPath-Tray-1A2B3C4D.exe"
        $script:AllowedPaths = @($trayPath)
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 811 -Path "C:/Users/one/Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1),
            (New-TestProcess -ProcessId 812 -Path $trayPath -UserSid $script:Student2 -CreationDate $t0.UtcDateTime -SessionId 1)
        )

        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        @($script:SessionMessages).Count | Should -Be 1
        $script:SessionMessages[0].SessionId | Should -Be 1
        [string]$script:SessionMessages[0].Message | Should -Match "VISUAL STUDIO CODE"
    }

    It "does not count the same student's tray icon from another session" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $trayPath = "$($script:Root)/tray/OpenPath-Tray-1A2B3C4D.exe"
        $script:AllowedPaths = @($trayPath)
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 813 -Path "C:/Users/one/Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 2),
            (New-TestProcess -ProcessId 814 -Path $trayPath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1)
        )

        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        @($script:SessionMessages).Count | Should -Be 1
        $script:SessionMessages[0].SessionId | Should -Be 2
        [string]$script:SessionMessages[0].Message | Should -Match "VISUAL STUDIO CODE"
    }

    It "ignores session 0 and non-positive sessions when sending the notice" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 821 -Path "C:/Users/one/Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 0),
            (New-TestProcess -ProcessId 822 -Path "C:/Users/one/notepad.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId -1)
        )

        $ledger = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        @($ledger.entries).Count | Should -Be 2
        @($script:SessionMessages).Count | Should -Be 0
    }

    It "does not treat <Scenario> as the tray icon" -TestCases @(
        @{ Scenario = "seven hex digits"; RelativePath = "tray/OpenPath-Tray-1234567.exe" },
        @{ Scenario = "an extra extension"; RelativePath = "tray/OpenPath-Tray-12345678.exe.exe" },
        @{ Scenario = "a tray subfolder"; RelativePath = "tray/sub/OpenPath-Tray-12345678.exe" },
        @{ Scenario = "another folder"; RelativePath = "other/OpenPath-Tray-12345678.exe" }
    ) {
        param($Scenario, $RelativePath)

        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $candidatePath = ([string]$script:Root) + "/" + $RelativePath
        $script:AllowedPaths = @($candidatePath)
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 831 -Path "C:/Users/one/Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1),
            (New-TestProcess -ProcessId 832 -Path $candidatePath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1)
        )

        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        @($script:SessionMessages).Count | Should -Be 1
    }

    It "counts the tray icon for <Scenario>" -TestCases @(
        @{ Scenario = "uppercase letters"; UseBackslashes = $false; RelativePath = "TRAY/OPENPATH-TRAY-12AB34CD.EXE" },
        @{ Scenario = "forward slashes"; UseBackslashes = $false; RelativePath = "tray/OpenPath-Tray-12345678.exe" },
        @{ Scenario = "backslashes"; UseBackslashes = $true; RelativePath = "tray\OpenPath-Tray-12345678.exe" }
    ) {
        param($Scenario, $UseBackslashes, $RelativePath)

        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $root = [string]$script:Root
        if ($UseBackslashes) {
            $candidatePath = $root.Replace("/", "\") + "\" + $RelativePath
        }
        else {
            $candidatePath = $root + "/" + $RelativePath
        }
        $script:AllowedPaths = @($candidatePath)
        $script:CimProcesses = @(
            (New-TestProcess -ProcessId 841 -Path "C:/Users/one/Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1),
            (New-TestProcess -ProcessId 842 -Path $candidatePath -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 1)
        )

        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120

        @($script:SessionMessages).Count | Should -Be 0
    }

    It "keeps the same ledger when the notice throws or returns false" {
        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $process = New-TestProcess -ProcessId 901 -Path "C:/Users/alumno/Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 2
        $script:CimProcesses = @($process)
        $script:Logs = [System.Collections.Generic.List[object]]::new()
        Mock Write-OpenPathLog {
            param($Message, $Level)
            $script:Logs.Add([pscustomobject]@{ Message = [string]$Message; Level = [string]$Level })
        }

        $baseline = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 120
        $baselineJson = Get-Content -LiteralPath (Get-OpenPathAppGraceLedgerPath -OpenPathRoot $script:Root) -Raw -Encoding UTF8
        $baselineReturned = $baseline | ConvertTo-Json -Depth 12 -Compress

        $makeRoot = {
            $root = Join-Path $TestDrive ("grace-" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path (Join-Path $root "data") -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path (Join-Path $root "data") "config.json"), ($script:Config | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))
            [System.IO.File]::WriteAllText((Join-Path (Join-Path $root "data") "whitelist.txt"), "example.org", [System.Text.UTF8Encoding]::new($false))
            return $root
        }

        foreach ($mode in @(
                @{ Throw = $true; Result = $true },
                @{ Throw = $false; Result = $false }
            )) {
            $root = & $makeRoot
            $script:SessionMessageThrows = [bool]$mode.Throw
            $script:SessionMessageResult = [bool]$mode.Result
            $script:Logs.Clear()

            $returned = Update-OpenPathAppGraceLedger -OpenPathRoot $root -NowUtc $t0 -GraceSeconds 120
            $savedJson = Get-Content -LiteralPath (Get-OpenPathAppGraceLedgerPath -OpenPathRoot $root) -Raw -Encoding UTF8
            $returnedJson = $returned | ConvertTo-Json -Depth 12 -Compress

            $savedJson | Should -Be $baselineJson
            $returnedJson | Should -Be $baselineReturned
            @($script:Logs | Where-Object { $_.Level -eq "WARN" }).Count | Should -BeGreaterThan 0
        }
    }

    It "uses a one second duration when GraceSeconds is <GraceSeconds>" -TestCases @(
        @{ GraceSeconds = 10 },
        @{ GraceSeconds = 5 }
    ) {
        param($GraceSeconds)

        $t0 = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $script:CimProcesses = @(New-TestProcess -ProcessId 911 -Path "C:/Users/alumno/Code.exe" -UserSid $script:Student1 -CreationDate $t0.UtcDateTime -SessionId 2)

        $null = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds $GraceSeconds

        @($script:SessionMessages).Count | Should -Be 1
        $script:SessionMessages[0].TimeoutSeconds | Should -Be 1
    }

    It "does not send a notice when enforcement regraces an overdue entry" {
        $now = [DateTimeOffset]::Parse("2026-12-18T10:00:00Z", [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        $process = New-TestProcess -ProcessId 921 -Path "C:/Users/alumno/Code.exe" -UserSid $script:Student1 -CreationDate $now.UtcDateTime -SessionId 2
        $script:CimProcesses = @($process)
        $ledger = [pscustomobject]@{
            schemaVersion     = 1
            desiredState      = "class"
            classroomListHash = ""
            featureActive     = $true
            updatedAt         = $now.ToString("o")
            entries           = @(
                [pscustomobject]@{
                    processId            = 921
                    creationDateUtcTicks = $now.UtcDateTime.Ticks
                    userSid              = $script:Student1
                    imagePath            = $process.ExecutablePath
                    publisherName        = "O=EXAMPLE"
                    productName          = "CODE"
                    requestable          = $true
                    deadlineUtc          = $now.AddSeconds(-400).ToString("o")
                }
            )
        }
        [System.IO.File]::WriteAllText((Get-OpenPathAppGraceLedgerPath -OpenPathRoot $script:Root), ($ledger | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))

        $outcomes = @(Invoke-OpenPathAppGraceEnforcement -OpenPathRoot $script:Root -NowUtc $now)

        @($outcomes)[0].Outcome | Should -Be "regraced"
        @($script:SessionMessages).Count | Should -Be 0
    }
}

Describe "AppControl grace task load contract" {
    BeforeAll {
        $script:WindowsRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
        $script:PowerShellPath = (Get-Process -Id $PID).Path

        function New-GraceContractChildScript {
            param([string]$Body)
            $rootLiteral = $script:WindowsRoot.Replace("'", "''")
            $template = @'
$ErrorActionPreference = 'Stop'
$WindowsRoot = '__WINDOWS_ROOT__'
$OpenPathRoot = $WindowsRoot
$scriptsRoot = Join-Path $WindowsRoot 'scripts'
$scriptPath = Join-Path $scriptsRoot 'Invoke-OpenPathAppGrace.ps1'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
if (@($errors).Count -gt 0) { throw ('parse: ' + ($errors -join '; ')) }
$loadStatements = [System.Collections.Generic.List[string]]::new()
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -isnot [System.Management.Automation.Language.PipelineAst]) { continue }
    $command = $statement.PipelineElements[0]
    if ($command -isnot [System.Management.Automation.Language.CommandAst]) { continue }
    $name = $command.GetCommandName()
    if ($name -in @('Import-Module', 'Initialize-OpenPathScriptSession') -or [string]$command.InvocationOperator -eq 'Dot') {
        $loadStatements.Add($statement.Extent.Text)
    }
}
foreach ($loadStatement in $loadStatements) {
    $scriptsLiteral = "'" + $scriptsRoot.Replace("'", "''") + "'"
    Invoke-Expression $loadStatement.Replace('$PSScriptRoot', $scriptsLiteral)
}
function Write-GraceResult([object]$Result) {
    [Console]::Out.WriteLine('OPENPATH_GRACE_RESULT:' + ($Result | ConvertTo-Json -Depth 6 -Compress))
}
__BODY__
'@
            return $template.Replace('__WINDOWS_ROOT__', $rootLiteral).Replace('__BODY__', $Body)
        }

        function Invoke-GraceContractChild {
            param([string]$Body)
            $tempScript = Join-Path $TestDrive ('grace-contract-' + [guid]::NewGuid().ToString('N') + '.ps1')
            try {
                [System.IO.File]::WriteAllText($tempScript, (New-GraceContractChildScript -Body $Body), [System.Text.UTF8Encoding]::new($false))
                $rawOutput = @(& $script:PowerShellPath -NoProfile -NonInteractive -File $tempScript 2>&1)
                $exitCode = $LASTEXITCODE
                $lines = @($rawOutput | ForEach-Object { [string]$_ })
                $marker = @($lines | Where-Object { $_.StartsWith('OPENPATH_GRACE_RESULT:') })
                if ($marker.Count -eq 0) {
                    throw "Child process produced no result (exit=$exitCode): $($lines -join ' | ')"
                }
                $result = $marker[-1].Substring('OPENPATH_GRACE_RESULT:'.Length) | ConvertFrom-Json
                return [pscustomobject]@{ ExitCode = $exitCode; Result = $result; Lines = $lines }
            }
            finally {
                if (Test-Path -LiteralPath $tempScript) {
                    Remove-Item -LiteralPath $tempScript -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    It "loads the modules and files in the order taken from Invoke-OpenPathAppGrace.ps1 without running the task" {
        $run = Invoke-GraceContractChild -Body @'
$result = [pscustomobject]@{
    LoadStatements = @($loadStatements)
    AppControlModule = [bool](Get-Module -Name AppControl)
    TransactionModule = [bool](Get-Module -Name AppControl.Transaction)
    GraceTaskLoaded = [bool](Get-Command -Name Invoke-OpenPathAppGraceTask -CommandType Function -ErrorAction SilentlyContinue)
}
Write-GraceResult $result
'@

        $run.ExitCode | Should -Be 0
        @($run.Result.LoadStatements).Count | Should -BeGreaterThan 5
        $run.Result.AppControlModule | Should -BeTrue
        $run.Result.TransactionModule | Should -BeTrue
        $run.Result.GraceTaskLoaded | Should -BeTrue
    }

    It "decides executables with the real task load and the exported MDM helper" {
        $run = Invoke-GraceContractChild -Body @'
$active = Test-OpenPathAppGracePolicyDecidesExecutables -PolicyXml '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Path="*\*" /></RuleCollection></AppLockerPolicy>'
$empty = Test-OpenPathAppGracePolicyDecidesExecutables -PolicyXml '<AppLockerPolicy Version="1" />'
$notConfigured = Test-OpenPathAppGracePolicyDecidesExecutables -PolicyXml '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="NotConfigured"><FilePathRule Path="*\*" /></RuleCollection></AppLockerPolicy>'
$result = [pscustomobject]@{
    HelperAvailable = [bool](Get-Command -Name Test-OpenPathMdmRuleCollectionActive -CommandType Function -ErrorAction SilentlyContinue)
    Active = [bool]$active
    Empty = [bool]$empty
    NotConfigured = [bool]$notConfigured
}
Write-GraceResult $result
'@

        $run.ExitCode | Should -Be 0
        $run.Result.HelperAvailable | Should -BeTrue
        $run.Result.Active | Should -BeTrue
        $run.Result.Empty | Should -BeFalse
        $run.Result.NotConfigured | Should -BeFalse
    }

    It "has every *-OpenPath* function used by AppControl.Grace.ps1 after the real task load" {
        $run = Invoke-GraceContractChild -Body @'
$gracePath = Join-Path $WindowsRoot 'lib\internal\AppControl.Grace.ps1'
$graceTokens = $null
$graceErrors = $null
$graceAst = [System.Management.Automation.Language.Parser]::ParseFile($gracePath, [ref]$graceTokens, [ref]$graceErrors)
if (@($graceErrors).Count -gt 0) { throw ('parse: ' + ($graceErrors -join '; ')) }
$names = @($graceAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
    ForEach-Object { $_.GetCommandName() } |
    Where-Object { $_ -and $_ -like '*-OpenPath*' } |
    Sort-Object -Unique)
$exceptions = @(
    # Invoke-OpenPathAppGraceTask defaults to the OpenPath-AppGrace task name when this optional catalog helper is not loaded.
    'Get-OpenPathScheduledTaskSpec'
)
$missing = @($names | Where-Object {
        $_ -notin $exceptions -and -not (Get-Command -Name $_ -CommandType Function -ErrorAction SilentlyContinue)
    })
$result = [pscustomobject]@{
    Used = @($names)
    Missing = @($missing)
}
Write-GraceResult $result
'@

        $run.ExitCode | Should -Be 0
        @($run.Result.Used).Count | Should -BeGreaterThan 20
        @($run.Result.Missing) | Should -BeNullOrEmpty
    }
}
