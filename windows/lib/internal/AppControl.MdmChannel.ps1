# AppControl MDM WMI bridge channel: writes and reads the local MDM AppLocker
# policy through root\cimv2\mdm\dmmap. Leaf helper, dot-sourced by AppControl.psm1
# and the system executor; holds no module state beyond the last error text.

if (-not (Get-Command -Name 'Get-OpenPathMdmAppLockerCollectionCatalog' -ErrorAction SilentlyContinue)) {
    $channelLeafPath = Join-Path $PSScriptRoot 'AppControl.Channel.ps1'
    if (Test-Path -LiteralPath $channelLeafPath -PathType Leaf) {
        . $channelLeafPath
    }
}
if (-not (Get-Command -Name 'Get-OpenPathScheduledTaskSpec' -ErrorAction SilentlyContinue)) {
    $catalogPath = Join-Path $PSScriptRoot 'ScheduledTaskCatalog.ps1'
    if (Test-Path -LiteralPath $catalogPath -PathType Leaf) {
        . $catalogPath
    }
}

$script:OpenPathMdmAppControlParentId = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'
$script:OpenPathMdmAppControlLastError = ''
$script:OpenPathMdmAppControlLastResultPath = ''
$script:OpenPathMdmAppControlLastReadPolicyXml = ''

function Get-OpenPathMdmAppControlParentId {
    [CmdletBinding()]
    param()

    return [string]$script:OpenPathMdmAppControlParentId
}

function Get-OpenPathMdmAppControlLastError {
    [CmdletBinding()]
    param()

    return [string]$script:OpenPathMdmAppControlLastError
}

function Get-OpenPathMdmAppControlLastReadPolicyXml {
    [CmdletBinding()]
    param()

    return [string]$script:OpenPathMdmAppControlLastReadPolicyXml
}

function Set-OpenPathMdmAppControlLastError {
    param([AllowNull()][AllowEmptyString()][string]$Message = '')

    $script:OpenPathMdmAppControlLastError = [string]$Message
}

function Join-OpenPathMdmPath {
    param(
        [Parameter(Mandatory = $true)][string]$Base,
        [Parameter(Mandatory = $true)][string[]]$Parts
    )

    if ($Base -match '^[A-Za-z]:' -or $Base -match '^[\\/]{2}') {
        $path = $Base.TrimEnd('\', '/')
        foreach ($part in @($Parts)) {
            $path += '\' + ([string]$part).Trim('\', '/')
        }
        return $path
    }
    $path = $Base
    foreach ($part in @($Parts)) {
        $path = Join-Path $path ([string]$part)
    }
    return $path
}

function ConvertFrom-OpenPathMdmPolicyPayload {
    param([AllowNull()][AllowEmptyString()][string]$Payload = '')

    $text = [string]$Payload
    if ([string]::IsNullOrWhiteSpace($text)) { return '' }
    $trimmed = $text.Trim()
    if (-not $trimmed.StartsWith('<')) {
        try { $trimmed = [System.Net.WebUtility]::HtmlDecode($trimmed) } catch { }
        $trimmed = ([string]$trimmed).Trim()
    }
    return $trimmed
}

function ConvertTo-OpenPathMdmCanonicalXmlText {
    param([AllowNull()][AllowEmptyString()][string]$XmlText = '')

    if ([string]::IsNullOrWhiteSpace($XmlText)) { return '' }
    try {
        $document = New-Object System.Xml.XmlDocument
        $document.PreserveWhitespace = $false
        $document.LoadXml($XmlText)
        return [string]$document.DocumentElement.OuterXml
    }
    catch {
        return $null
    }
}

function Test-OpenPathMdmRuleCollectionActive {
    param([AllowNull()][object]$Collection)

    if ($null -eq $Collection) { return $false }
    if ($Collection -isnot [System.Xml.XmlElement]) { return $false }
    if ([string]$Collection.GetAttribute('EnforcementMode') -eq 'NotConfigured') { return $false }
    $elementRules = @($Collection.ChildNodes | Where-Object {
            $null -ne $_ -and $_.NodeType -eq [System.Xml.XmlNodeType]::Element
        })
    return ($elementRules.Count -gt 0)
}

function ConvertTo-OpenPathMdmComparableXmlText {
    param([AllowNull()][AllowEmptyString()][string]$XmlText = '')

    $canonical = ConvertTo-OpenPathMdmCanonicalXmlText -XmlText $XmlText
    if ($null -eq $canonical) { return $null }
    try {
        $document = New-Object System.Xml.XmlDocument
        $document.PreserveWhitespace = $false
        $document.LoadXml($canonical)
        if ($document.DocumentElement -and $document.DocumentElement.LocalName -eq 'AppLockerPolicy') {
            foreach ($collection in @($document.AppLockerPolicy.RuleCollection)) {
                if ($null -eq $collection) { continue }
                $type = [string]$collection.GetAttribute('Type')
                if ($type -in @('Exe', 'Script', 'Appx')) { continue }
                if ($type -in @('Msi', 'Dll') -and (Test-OpenPathMdmRuleCollectionActive -Collection $collection)) { continue }
                [void]$collection.ParentNode.RemoveChild($collection)
            }
        }
        return [string]$document.DocumentElement.OuterXml
    }
    catch {
        return $null
    }
}

function Test-OpenPathMdmPolicyXmlEqual {
    param(
        [AllowNull()][AllowEmptyString()][string]$Expected = '',
        [AllowNull()][AllowEmptyString()][string]$Actual = ''
    )

    if ([string]::IsNullOrWhiteSpace($Expected) -and [string]::IsNullOrWhiteSpace($Actual)) { return $true }
    if ([string]::IsNullOrWhiteSpace($Expected) -or [string]::IsNullOrWhiteSpace($Actual)) { return $false }
    $expectedCanonical = ConvertTo-OpenPathMdmComparableXmlText -XmlText $Expected
    $actualCanonical = ConvertTo-OpenPathMdmComparableXmlText -XmlText $Actual
    if ($null -eq $expectedCanonical -or $null -eq $actualCanonical) { return $false }
    return [string]::Equals($expectedCanonical, $actualCanonical, [System.StringComparison]::Ordinal)
}

function Test-OpenPathMdmClassNotFoundError {
    param([AllowNull()][object]$ErrorRecord)

    if ($null -eq $ErrorRecord) { return $false }
    $message = ''
    $fullyQualifiedId = ''
    if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) {
        if ($null -ne $ErrorRecord.Exception) {
            $message = [string]$ErrorRecord.Exception.Message
            if ($null -ne $ErrorRecord.Exception.InnerException) {
                $message = $message + ' ' + [string]$ErrorRecord.Exception.InnerException.Message
            }
        }
        $fullyQualifiedId = [string]$ErrorRecord.FullyQualifiedErrorId
    }
    elseif ($ErrorRecord.PSObject.Properties['Exception'] -and $null -ne $ErrorRecord.Exception) {
        $message = [string]$ErrorRecord.Exception.Message
        if ($ErrorRecord.PSObject.Properties['FullyQualifiedErrorId']) {
            $fullyQualifiedId = [string]$ErrorRecord.FullyQualifiedErrorId
        }
    }
    else {
        $message = [string]$ErrorRecord
    }
    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = [string]$ErrorRecord
    }
    if ($message -match '(?i)(invalid class|WBEM_E_INVALID_CLASS|MI_RESULT_INVALID_CLASS|0x80041010)') { return $true }
    if ($fullyQualifiedId -match '(?i)(MI_RESULT_INVALID_CLASS|HRESULT 0x80041010|0x80041010)') { return $true }
    return $false
}

function Get-OpenPathMdmClassInstances {
    param(
        [Parameter(Mandatory = $true)][string]$CollectionKey,
        [switch]$OwnOnly,
        [switch]$RequireClass
    )

    if (-not (Get-Command -Name 'Get-CimInstance' -ErrorAction SilentlyContinue)) {
        throw 'appcontrol_mdm_wmi_unavailable'
    }
    $catalog = Get-OpenPathMdmAppLockerCleanupCollectionCatalog
    if (-not $catalog.Contains($CollectionKey)) {
        $catalog = Get-OpenPathMdmAppLockerCollectionCatalog
    }
    if (-not $catalog.Contains($CollectionKey)) { throw 'appcontrol_mdm_collection_invalid' }
    $spec = $catalog[$CollectionKey]
    $isOptional = $false
    if ($spec.Contains('Optional')) { $isOptional = [bool]$spec['Optional'] }
    $namespace = Get-OpenPathMdmAppLockerNamespace
    if ($isOptional -and (Get-Command -Name 'Get-CimClass' -ErrorAction SilentlyContinue)) {
        try {
            $null = Get-CimClass -Namespace $namespace -ClassName ([string]$spec.Class) -ErrorAction Stop
        }
        catch {
            if (Test-OpenPathMdmClassNotFoundError -ErrorRecord $_) {
                if ($RequireClass) { throw 'appcontrol_mdm_class_unavailable' }
                return @()
            }
            throw
        }
    }
    try {
        $instances = @(Get-CimInstance -Namespace $namespace -ClassName ([string]$spec.Class) -ErrorAction Stop)
    }
    catch {
        if ($isOptional -and (Test-OpenPathMdmClassNotFoundError -ErrorRecord $_)) {
            if ($RequireClass) { throw 'appcontrol_mdm_class_unavailable' }
            return @()
        }
        throw
    }
    if (-not $OwnOnly) { return $instances }
    return @($instances | Where-Object {
            $null -ne $_ -and
            $_.PSObject.Properties['ParentID'] -and
            [string]$_.ParentID -eq [string]$script:OpenPathMdmAppControlParentId
        })
}

function Get-OpenPathMdmCollectionMap {
    [CmdletBinding()]
    param(
        [switch]$IncludeCleanupCollections
    )

    $catalog = if ($IncludeCleanupCollections) {
        Get-OpenPathMdmAppLockerCleanupCollectionCatalog
    }
    else {
        Get-OpenPathMdmAppLockerCollectionCatalog
    }
    $map = @{}
    foreach ($key in $catalog.Keys) {
        $map[[string]$key] = ''
        $spec = $catalog[$key]
        $own = @(Get-OpenPathMdmClassInstances -CollectionKey $key -OwnOnly)
        $instance = @($own | Where-Object {
                $_.PSObject.Properties['InstanceID'] -and
                [string]$_.InstanceID -eq [string]$spec.Instance
            } | Select-Object -First 1)
        if ($instance.Count -eq 0) { continue }
        $payload = if ($instance[0].PSObject.Properties['Policy'] -and $null -ne $instance[0].Policy) {
            [string]$instance[0].Policy
        }
        else { '' }
        $decoded = ConvertFrom-OpenPathMdmPolicyPayload -Payload $payload
        if ([string]::IsNullOrWhiteSpace($decoded)) { continue }
        try {
            $document = New-Object System.Xml.XmlDocument
            $document.LoadXml($decoded)
            if ($document.DocumentElement.LocalName -ne 'RuleCollection') { continue }
        }
        catch { continue }
        $map[[string]$key] = $decoded
    }
    return $map
}

function Get-OpenPathMdmAppLockerPolicyXml {
    <#
    .SYNOPSIS
        Rebuilds the AppLocker policy XML from the OpenPath instances in the MDM bridge.
    #>
    [CmdletBinding()]
    param()

    $catalog = Get-OpenPathMdmAppLockerCleanupCollectionCatalog
    $map = Get-OpenPathMdmCollectionMap -IncludeCleanupCollections
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $catalog.Keys) {
        $collectionXml = [string]$map[[string]$key]
        if (-not [string]::IsNullOrWhiteSpace($collectionXml)) {
            [void]$parts.Add($collectionXml)
        }
    }
    if ($parts.Count -eq 0) { return '' }
    return "<AppLockerPolicy Version=`"1`">`n" + ($parts -join "`n") + "`n</AppLockerPolicy>"
}

function Set-OpenPathMdmAppLockerPolicy {
    <#
    .SYNOPSIS
        Writes the Exe, Script and Appx collections to the OpenPath MDM group.
    .DESCRIPTION
        Empty collections delete the OpenPath instance instead of writing an
        empty RuleCollection. Instances of other MDM groups are never touched.
        Returns true only when the bridge readback matches what was written.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$PolicyXml
    )

    Set-OpenPathMdmAppControlLastError -Message ''
    $fullCatalog = Get-OpenPathMdmAppLockerCleanupCollectionCatalog
    try {
        if ([string]::IsNullOrWhiteSpace($PolicyXml)) {
            throw 'appcontrol_mdm_policy_invalid'
        }
        $policyDocument = [xml]$PolicyXml
        if ($policyDocument.DocumentElement -and $policyDocument.DocumentElement.LocalName -ne 'AppLockerPolicy') {
            throw 'appcontrol_mdm_policy_invalid'
        }
        $namespace = Get-OpenPathMdmAppLockerNamespace
        $expected = @{}
        foreach ($key in $fullCatalog.Keys) {
            $expected[[string]$key] = ''
            $spec = $fullCatalog[$key]
            $collection = @($policyDocument.AppLockerPolicy.RuleCollection | Where-Object {
                    $null -ne $_ -and $_.NodeType -eq [System.Xml.XmlNodeType]::Element -and
                    $_.GetAttribute('Type') -eq [string]$key
                } | Select-Object -First 1)
            $active = ($collection.Count -gt 0) -and (Test-OpenPathMdmRuleCollectionActive -Collection $collection[0])
            if (-not $active) {
                $own = @(Get-OpenPathMdmClassInstances -CollectionKey $key -OwnOnly)
                foreach ($instance in @($own)) {
                    Remove-CimInstance -CimInstance $instance -ErrorAction Stop
                }
                $remaining = @(Get-OpenPathMdmClassInstances -CollectionKey $key -OwnOnly)
                if ($remaining.Count -gt 0) {
                    Set-OpenPathMdmAppControlLastError -Message 'appcontrol_mdm_policy_remove_unverified'
                    return $false
                }
                $expected[[string]$key] = ''
                continue
            }

            $collectionXml = [string]$collection[0].OuterXml
            $payload = [System.Net.WebUtility]::HtmlEncode($collectionXml)
            $own = @(Get-OpenPathMdmClassInstances -CollectionKey $key -OwnOnly -RequireClass)
            $matching = @($own | Where-Object {
                    $_.PSObject.Properties['InstanceID'] -and
                    [string]$_.InstanceID -eq [string]$spec.Instance
                })
            if ($matching.Count -gt 0) {
                $target = $matching[0]
                if ($target.PSObject.Properties['Policy']) {
                    $target.Policy = $payload
                }
                else {
                    $target | Add-Member -MemberType NoteProperty -Name Policy -Value $payload -Force
                }
                Set-CimInstance -CimInstance $target -ErrorAction Stop
                foreach ($extra in @($own | Where-Object { -not [object]::ReferenceEquals($_, $target) })) {
                    Remove-CimInstance -CimInstance $extra -ErrorAction Stop
                }
            }
            else {
                $properties = @{
                    ParentID = [string]$script:OpenPathMdmAppControlParentId
                    InstanceID = [string]$spec.Instance
                    Policy = $payload
                }
                New-CimInstance -Namespace $namespace -ClassName ([string]$spec.Class) -Property $properties -ErrorAction Stop | Out-Null
                foreach ($extra in @($own)) {
                    Remove-CimInstance -CimInstance $extra -ErrorAction Stop
                }
            }
            $expected[[string]$key] = $collectionXml
        }

        $readbackMap = Get-OpenPathMdmCollectionMap -IncludeCleanupCollections
        foreach ($key in $fullCatalog.Keys) {
            if (-not (Test-OpenPathMdmPolicyXmlEqual -Expected ([string]$expected[[string]$key]) -Actual ([string]$readbackMap[[string]$key]))) {
                Set-OpenPathMdmAppControlLastError -Message 'appcontrol_mdm_policy_readback_mismatch'
                return $false
            }
        }
        return $true
    }
    catch {
        Set-OpenPathMdmAppControlLastError -Message ([string]$_)
        return $false
    }
}

function Remove-OpenPathMdmAppLockerPolicy {
    <#
    .SYNOPSIS
        Removes every AppLocker MDM instance in the OpenPath group.
    #>
    [CmdletBinding()]
    param()

    Set-OpenPathMdmAppControlLastError -Message ''
    $catalog = Get-OpenPathMdmAppLockerCleanupCollectionCatalog
    try {
        foreach ($key in $catalog.Keys) {
            foreach ($instance in @(Get-OpenPathMdmClassInstances -CollectionKey $key -OwnOnly)) {
                Remove-CimInstance -CimInstance $instance -ErrorAction Stop
            }
        }
        foreach ($key in $catalog.Keys) {
            $remaining = @(Get-OpenPathMdmClassInstances -CollectionKey $key -OwnOnly)
            if ($remaining.Count -gt 0) {
                Set-OpenPathMdmAppControlLastError -Message 'appcontrol_mdm_policy_remove_unverified'
                return $false
            }
        }
        return $true
    }
    catch {
        Set-OpenPathMdmAppControlLastError -Message ([string]$_)
        return $false
    }
}

function Test-OpenPathAppControlRunningAsSystem {
    [CmdletBinding()]
    param()

    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        if ($null -ne $identity -and $null -ne $identity.User) {
            return ([string]$identity.User.Value -eq 'S-1-5-18')
        }
    }
    catch { }
    return $false
}

function Set-OpenPathAppControlSystemPathAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$Directory
    )

    $runningOnWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT'
    if (-not $runningOnWindows) { return }
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $sddl = if ($Directory) {
            'O:SYG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
        }
        else {
            'O:SYG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)'
        }
        $acl.SetSecurityDescriptorSddlForm($sddl)
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    }
    catch {
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "Failed to restrict AppControl MDM bridge path ACL: $_" -Level WARN
        }
    }
}

function Invoke-OpenPathAppControlAsSystem {
    <#
    .SYNOPSIS
        Applies, removes or reads the MDM AppLocker policy from an elevated administrator process.
    .DESCRIPTION
        The MDM WMI bridge only accepts SYSTEM. When this process is already
        SYSTEM the channel function runs directly. Otherwise a one-use SYSTEM
        scheduled task reads a restricted request file and writes a restricted
        result file; the caller waits up to TimeoutSeconds (60 by default).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Apply', 'Remove', 'Read')]
        [string]$Action,

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [AllowNull()][AllowEmptyString()][string]$PolicyXml = '',

        [ValidateRange(1, 600)]
        [int]$TimeoutSeconds = 60
    )

    Set-OpenPathMdmAppControlLastError -Message ''
    $script:OpenPathMdmAppControlLastResultPath = ''
    $script:OpenPathMdmAppControlLastReadPolicyXml = ''
    if (Test-OpenPathAppControlRunningAsSystem) {
        if ($Action -eq 'Remove') {
            return [bool](Remove-OpenPathMdmAppLockerPolicy)
        }
        if ($Action -eq 'Read') {
            try {
                $script:OpenPathMdmAppControlLastReadPolicyXml = [string](Get-OpenPathMdmAppLockerPolicyXml)
                return $true
            }
            catch {
                Set-OpenPathMdmAppControlLastError -Message ([string]$_)
                return $false
            }
        }
        return [bool](Set-OpenPathMdmAppLockerPolicy -PolicyXml ([string]$PolicyXml))
    }

    $scriptPath = ''
    try {
        if (Get-Command -Name 'Get-OpenPathScheduledTaskSpec' -ErrorAction SilentlyContinue) {
            $taskSpec = Get-OpenPathScheduledTaskSpec -TaskType AppControlSystem
            $taskName = [string]$taskSpec.Name
            $relativeScript = ([string]$taskSpec.Script).Replace('\', '/')
            $scriptPath = Join-OpenPathMdmPath -Base $OpenPathRoot -Parts @($relativeScript -split '/')
        }
        else {
            $taskName = 'OpenPath-AppControlSystem'
        }
        if ([string]::IsNullOrWhiteSpace($scriptPath) -or -not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
            $windowsRoot = Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent
            $scriptPath = Join-OpenPathMdmPath -Base $windowsRoot -Parts @('scripts', 'Invoke-OpenPathAppControlSystem.ps1')
        }
    }
    catch {
        Set-OpenPathMdmAppControlLastError -Message ([string]$_)
        return $false
    }

    $requestPath = ''
    $resultPath = ''
    $registered = $false
    try {
        foreach ($commandName in @('New-ScheduledTaskAction', 'New-ScheduledTaskPrincipal', 'New-ScheduledTaskTrigger', 'New-ScheduledTaskSettingsSet', 'Register-ScheduledTask', 'Start-ScheduledTask', 'Unregister-ScheduledTask')) {
            if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
                throw "appcontrol_mdm_system_task_unavailable: $commandName"
            }
        }
        $stateDir = Join-OpenPathMdmPath -Base $OpenPathRoot -Parts @('data', 'appcontrol-system')
        if (-not (Test-Path -LiteralPath $stateDir -PathType Container)) {
            New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
        }
        Set-OpenPathAppControlSystemPathAcl -Path $stateDir -Directory
        $requestPath = Join-OpenPathMdmPath -Base $stateDir -Parts @('request.json')
        $resultPath = Join-OpenPathMdmPath -Base $stateDir -Parts @('result.json')
        $script:OpenPathMdmAppControlLastResultPath = $resultPath
        if (Test-Path -LiteralPath $resultPath -PathType Leaf) {
            Remove-Item -LiteralPath $resultPath -Force -ErrorAction SilentlyContinue
        }
        $request = [pscustomobject][ordered]@{
            action = [string]$Action
            policyXml = [string]$PolicyXml
            resultPath = [string]$resultPath
            openPathRoot = [string]$OpenPathRoot
        }
        $requestJson = $request | ConvertTo-Json -Depth 10
        [System.IO.File]::WriteAllText($requestPath, $requestJson, [System.Text.UTF8Encoding]::new($false))
        Set-OpenPathAppControlSystemPathAcl -Path $requestPath

        $actionDefinition = New-ScheduledTaskAction -Execute 'PowerShell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -RequestPath "{1}"' -f $scriptPath, $requestPath)
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest
        $trigger = New-ScheduledTaskTrigger -Once -At ([DateTime]::UtcNow.AddYears(10))
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Seconds $TimeoutSeconds)
        Register-ScheduledTask -TaskName $taskName -Action $actionDefinition -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
        $registered = $true
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop

        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        $result = $null
        while ([DateTime]::UtcNow -lt $deadline) {
            if (Test-Path -LiteralPath $resultPath -PathType Leaf) {
                try {
                    $resultText = [System.IO.File]::ReadAllText($resultPath, [System.Text.UTF8Encoding]::new($false))
                    if (-not [string]::IsNullOrWhiteSpace($resultText)) {
                        $parsed = $resultText | ConvertFrom-Json -ErrorAction Stop
                        if ($null -ne $parsed -and $parsed.PSObject.Properties['Success']) {
                            $result = $parsed
                            break
                        }
                    }
                }
                catch { }
            }
            Start-Sleep -Milliseconds 200
        }
        if ($null -eq $result) {
            Set-OpenPathMdmAppControlLastError -Message 'appcontrol_mdm_system_timeout'
            return $false
        }
        if (-not [bool]$result.Success) {
            $errorText = if ($result.PSObject.Properties['Error']) { [string]$result.Error } else { '' }
            Set-OpenPathMdmAppControlLastError -Message $errorText
            return $false
        }
        if ($Action -eq 'Read' -and $result.PSObject.Properties['PolicyXml']) {
            $script:OpenPathMdmAppControlLastReadPolicyXml = [string]$result.PolicyXml
        }
        return $true
    }
    catch {
        Set-OpenPathMdmAppControlLastError -Message ([string]$_)
        return $false
    }
    finally {
        if ($registered) {
            try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null } catch { }
        }
        if (-not [string]::IsNullOrWhiteSpace($requestPath) -and (Test-Path -LiteralPath $requestPath -PathType Leaf)) {
            Remove-Item -LiteralPath $requestPath -Force -ErrorAction SilentlyContinue
        }
    }
}
