# Live rung of the cross-platform firewall contract scenarios: REAL
# Set-OpenPathFirewall apply + REAL Get-NetFirewallRule state on the
# self-hosted lab runner. Invoked ONLY by
# tests/e2e/ci/run-windows-contract-scenarios.ps1 (guarded); the whole
# Describe self-skips without the guard env so an accidental discovery of
# this file never mutates firewall state.

BeforeDiscovery {
    $script:liveAllowed = (
        $env:RUNNER_ENVIRONMENT -eq 'self-hosted' -and
        $env:OPENPATH_CONTRACT_REAL_FIREWALL -eq '1' -and
        $IsWindows
    )
    Import-Module (Join-Path $PSScriptRoot 'contract-scenarios' 'ContractScenarios.Helpers.psm1') -Force

    $script:windowsScenarioCases = @()
    $script:windowsDnsCases = @()
    if ($script:liveAllowed) {
        foreach ($scenario in @(Get-ContractScenarios -Platform windows)) {
            $script:windowsScenarioCases += @{ Id = [string]$scenario.id }
        }
        $script:windowsDnsCases = @(Get-ContractWindowsDnsCases)
    }
}

Describe 'Live firewall contract scenarios (self-hosted lab runner only)' -Skip:(-not $script:liveAllowed) {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'contract-scenarios' 'ContractScenarios.Helpers.psm1') -Force
        $libPath = Join-Path $PSScriptRoot '..' '..' 'windows' 'lib'
        Import-Module (Join-Path $libPath 'Common.psm1') -Force -Global
        Import-Module (Join-Path $libPath 'Firewall.psm1') -Force -Global

        if (-not (Test-AdminPrivileges)) {
            throw 'The live contract rung requires administrator privileges.'
        }

        # Acrylic first: the firewall policy only lets the proxy reach its
        # upstream when the executable is there, and the download needs open DNS.
        . (Join-Path $PSScriptRoot 'ci' 'windows-direct-runtime-staging.ps1')
        Install-OpenPathDirectRunnerAcrylic -RepoRoot (Join-Path $PSScriptRoot '..' '..')
        Import-Module (Join-Path $libPath 'DNS.psm1') -Force -Global
        if (-not (Update-AcrylicHost -WhitelistedDomains @(Get-ContractWindowsWhitelist))) {
            throw 'The scenario whitelist could not be written to Acrylic.'
        }

        # All windows-scoped scenario flags map to Windows defaults (Task 6
        # table), so a single real apply serves every scenario snapshot.
        $script:applied = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8'
        $script:liveRules = @(Get-ContractLiveFirewallRules)

        if (-not (Restart-AcrylicService)) {
            throw 'Acrylic did not start with the scenario whitelist.'
        }
    }

    AfterAll {
        # Restore the runner; the workflow's reset-self-hosted-windows-runner
        # step is the backstop if this suite dies mid-flight.
        if (Get-Command -Name Remove-OpenPathFirewall -ErrorAction SilentlyContinue) {
            Remove-OpenPathFirewall | Out-Null
        }
        if (Get-Command -Name Stop-AcrylicService -ErrorAction SilentlyContinue) {
            Stop-AcrylicService | Out-Null
        }
    }

    It 'applies the policy end-to-end (no mid-apply abort; regression 33d67ea4)' {
        $script:applied | Should -BeTrue
        $script:liveRules.Count | Should -BeGreaterThan 0
    }

    It 'satisfies <Id> egress expectations and rule-state invariants' -ForEach $script:windowsScenarioCases {
        $scenario = Get-ContractScenario -Id $Id

        foreach ($entry in @(Get-ContractWindowsEgressExpectations -Scenario $scenario)) {
            $protocol = if ($entry.PSObject.Properties['proto'] -and $entry.proto) { [string]$entry.proto } else { 'tcp' }
            $verdict = Get-ContractWindowsEgressVerdict -Rules $script:liveRules `
                -Dest ([string]$entry.dest) -Protocol $protocol -Port ([int]$entry.port)
            $verdict | Should -Be ([string]$entry.verdict) `
                -Because "egress $($entry.dest) $protocol/$($entry.port) against live rule state"
        }

        $invariants = @()
        if ($scenario.expect.PSObject.Properties['invariants'] -and $scenario.expect.invariants) {
            $invariants = @($scenario.expect.invariants)
        }
        foreach ($invariant in $invariants) {
            Test-ContractRuleSetInvariant -Invariant $invariant -Rules $script:liveRules |
                Should -BeIn @('pass', 'skipped') -Because "invariant $invariant against live rule state"
        }
    }

    It 'answers <Family> for <DnsHost> as <Expectation> through Acrylic (<Id>)' -ForEach $script:windowsDnsCases {
        # A dead proxy gives no answers, which would pass as "blocked".
        Test-OpenPathAcrylicControlQuery | Should -BeTrue -Because 'the local proxy must be answering'

        # Only a real answer depends on the upstream, so only that one is retried.
        $attempts = if ($Expectation -eq 'real') { 10 } else { 1 }
        for ($attempt = 1; $attempt -le $attempts; $attempt++) {
            $answers = @(
                Resolve-DnsName -Name $DnsHost -Server 127.0.0.1 -Type $Family.ToUpperInvariant() -DnsOnly -ErrorAction SilentlyContinue |
                    Where-Object { $_.PSObject.Properties['IPAddress'] } |
                    ForEach-Object { [string]$_.IPAddress }
            )
            $matched = Test-ContractDnsAnswer -Family $Family -Expectation $Expectation -Addresses $answers
            if ($matched) { break }
            Start-Sleep -Seconds 1
        }
        $matched | Should -BeTrue -Because "$DnsHost must answer $Family as $Expectation, got: $($answers -join ', ')"
    }
}
