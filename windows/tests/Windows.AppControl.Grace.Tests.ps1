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
        $script:AllowedPaths = @()
        $script:PolicyCalls = [System.Collections.Generic.List[string]]::new()
        $script:TaskkillCalls = [System.Collections.Generic.List[string]]::new()
        $script:TaskkillExitCode = 0
        $script:SetTaskCalls = [System.Collections.Generic.List[object]]::new()
        $script:AclCalls = [System.Collections.Generic.List[object]]::new()
        $script:EffectivePolicyXml = '<AppLockerPolicy Version="1" />'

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
            param($ClassName, $ErrorAction)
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
            $global:LASTEXITCODE = [int]$script:TaskkillExitCode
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
        function global:Set-OpenPathCapabilityStorageAcl {
            param($Path, $Profile)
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

        Set-OpenPathAppGraceTrigger -NextDeadlineUtc $deadline
        $script:SetTaskCalls.Count | Should -Be 1
        $script:SetTaskCalls[0].TaskName | Should -Be "OpenPath-AppGrace"
        $script:SetTaskCalls[0].Trigger.At.ToUniversalTime() | Should -Be $deadline.UtcDateTime

        Set-OpenPathAppGraceTrigger -Disable
        $script:SetTaskCalls.Count | Should -Be 2
        $script:SetTaskCalls[1].TaskName | Should -Be "OpenPath-AppGrace"
        $script:SetTaskCalls[1].Trigger.Enabled | Should -BeFalse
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
        $hadTestAppLocker = Get-Command -Name Test-AppLockerPolicy -ErrorAction SilentlyContinue
        try {
            Remove-Item Function:\Test-AppLockerPolicy -ErrorAction SilentlyContinue
            $ledger = Update-OpenPathAppGraceLedger -OpenPathRoot $script:Root -NowUtc $t0 -GraceSeconds 60
            @($ledger.entries).Count | Should -Be 0
            $null = Invoke-OpenPathAppGraceEnforcement -OpenPathRoot $script:Root -NowUtc $t0.AddSeconds(120)
            $script:TaskkillCalls.Count | Should -Be 0
            @($logs | Where-Object { $_ -match 'appcontrol_running_apps_not_closed' }).Count | Should -BeGreaterThan 0
        }
        finally {
            if ($hadTestAppLocker) {
                function global:Test-AppLockerPolicy { param($XmlPolicy, $Path, $User, $ErrorAction) }
            }
        }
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
}
