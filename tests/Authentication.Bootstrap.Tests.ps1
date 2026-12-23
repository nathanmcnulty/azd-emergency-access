BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../scripts/EmergencyAccess.GraphCollections.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../src/functions/shared/EmergencyAccess.Remediation.psm1') -Force
    $bootstrapPath = Join-Path $PSScriptRoot '..\scripts\Bootstrap-Tenant.ps1'
    $tokens = $null
    $parseErrors = $null
    $script:bootstrapAst = [System.Management.Automation.Language.Parser]::ParseFile(
        $bootstrapPath,
        [ref]$tokens,
        [ref]$parseErrors
    )
    $parseErrors | Should -BeNullOrEmpty

    function Import-BootstrapFunction {
        param([Parameter(Mandatory)][string] $Name)

        $definition = $script:bootstrapAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq $Name
        }, $true)
        $definition | Should -Not -BeNullOrEmpty
        Set-Item -Path "Function:\global:$Name" -Value $definition.Body.GetScriptBlock()
    }

    foreach ($name in @(
        'Test-Interactive',
        'Invoke-Graph',
        'Set-AzdValue',
        'Clear-AzdValue',
        'Get-GraphCollection',
        'Get-EmergencySecurityKeyInventory',
        'Assert-EmergencyUserSuitable',
        'Resolve-EmergencyGroup',
        'Ensure-GraphAppRoles',
        'Ensure-FunctionApiRoleAssignment',
        'Assert-DistinctEmergencyUsers',
        'Confirm-EmergencyGroupAdoption',
        'Test-PasskeyRestrictionAllowsKey',
        'Assert-PasskeyPolicyApplicable',
        'Assert-EmergencySecurityKeys',
        'Invoke-TapOnboarding',
        'Invoke-EmergencySecurityKeyDrill'
    )) {
        Import-BootstrapFunction $name
    }
}

AfterAll {
    foreach ($name in @(
        'Test-Interactive',
        'Invoke-Graph',
        'Set-AzdValue',
        'Clear-AzdValue',
        'Get-GraphCollection',
        'Get-EmergencySecurityKeyInventory',
        'Assert-EmergencyUserSuitable',
        'Resolve-EmergencyGroup',
        'Ensure-GraphAppRoles',
        'Ensure-FunctionApiRoleAssignment',
        'Assert-DistinctEmergencyUsers',
        'Confirm-EmergencyGroupAdoption',
        'Test-PasskeyRestrictionAllowsKey',
        'Assert-PasskeyPolicyApplicable',
        'Assert-EmergencySecurityKeys',
        'Invoke-TapOnboarding',
        'Invoke-EmergencySecurityKeyDrill'
    )) {
        Remove-Item -Path "Function:\global:$Name" -ErrorAction SilentlyContinue
    }
}

Describe 'Emergency identity bootstrap behavior' {
    BeforeEach {
        $env:AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH = $null
        $env:AZD_ADOPTED_EMERGENCY_GROUP_ID = $null
        $env:AZD_ENABLE_TAP_POLICY = 'true'
        $script:graphRoot = 'https://graph.microsoft.com'
    }

    AfterEach {
        $env:AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH = $null
        $env:AZD_ADOPTED_EMERGENCY_GROUP_ID = $null
        $env:AZD_ENABLE_TAP_POLICY = $null
        $env:AZD_DEPLOYMENT_MODE = $null
        $env:AZD_FUNCTION_AUTH_CLIENT_ID = $null
    }

    It 'treats an empty assignment page as absence in <Mode> mode' -ForEach @(
        @{ Mode = 'normal'; Strict = $false }
        @{ Mode = 'strict'; Strict = $true }
    ) {
        $env:AZD_DEPLOYMENT_MODE = 'sentinel-function'
        $env:AZD_FUNCTION_AUTH_CLIENT_ID = 'fixture-app'
        Mock Invoke-MgGraphRequest {
            if ($Uri -like '*/appRoleAssignments') { return '{"value":[]}' }
            return (@{ value = @(@{
                id = 'fixture-resource'
                appRoles = @('Policy.Read.All', 'Policy.ReadWrite.ConditionalAccess', 'Application.Read.All', 'EmergencyAccess.Remediate') |
                    ForEach-Object { @{ id = $_; value = $_; allowedMemberTypes = @('Application') } }
            }) }) | ConvertTo-Json -Depth 24 -Compress
        } -ParameterFilter { $Method -eq 'GET' }
        Mock Invoke-MgGraphRequest { } -ParameterFilter { $Method -eq 'POST' }

        & {
            if ($Strict) { Set-StrictMode -Version Latest } else { Set-StrictMode -Off }
            Ensure-GraphAppRoles -PrincipalId 'fixture-principal'
            Ensure-FunctionApiRoleAssignment -PrincipalId 'fixture-principal'
        }

        Should -Invoke Invoke-MgGraphRequest -Exactly -Times 4 -ParameterFilter { $Method -eq 'POST' }
    }

    It 'fails closed on a <Shape> assignment page before granting either role set' -ForEach @(
        @{ Shape = 'missing'; Response = @{} }
        @{ Shape = 'null'; Response = @{ value = $null } }
        @{ Shape = 'scalar'; Response = @{ value = @{ appRoleId = 'fixture-role'; resourceId = 'fixture-resource' } } }
        @{ Shape = 'invalid-row'; Response = @{ value = @(@{ appRoleId = 'fixture-role' }) } }
    ) {
        $script:assignmentPage = $Response
        $env:AZD_DEPLOYMENT_MODE = 'sentinel-function'
        $env:AZD_FUNCTION_AUTH_CLIENT_ID = 'fixture-app'
        Mock Invoke-MgGraphRequest {
            if ($Uri -like '*/appRoleAssignments') { return (ConvertTo-Json -InputObject $script:assignmentPage -Depth 24 -Compress) }
            return (@{ value = @(@{
                id = 'fixture-resource'
                appRoles = @('Policy.Read.All', 'Policy.ReadWrite.ConditionalAccess', 'Application.Read.All', 'EmergencyAccess.Remediate') |
                    ForEach-Object { @{ id = $_; value = $_; allowedMemberTypes = @('Application') } }
            }) }) | ConvertTo-Json -Depth 24 -Compress
        } -ParameterFilter { $Method -eq 'GET' }
        Mock Invoke-MgGraphRequest { throw 'Unexpected assignment write.' } -ParameterFilter { $Method -eq 'POST' }

        & {
            Set-StrictMode -Version Latest
            { Ensure-GraphAppRoles -PrincipalId 'fixture-principal' } | Should -Throw 'Microsoft Graph*'
            { Ensure-FunctionApiRoleAssignment -PrincipalId 'fixture-principal' } | Should -Throw 'Microsoft Graph*'
        }

        Should -Invoke Invoke-MgGraphRequest -Exactly -Times 0 -ParameterFilter { $Method -eq 'POST' }
    }

    It 'does not attempt a role grant after Graph denies assignment read access' {
        Mock Invoke-MgGraphRequest {
            if ($Uri -like '*/appRoleAssignments') { throw 'HTTP 403 fixture assignment read denied' }
            return (@{ value = @(@{
                id = 'fixture-resource'
                appRoles = @('Policy.Read.All', 'Policy.ReadWrite.ConditionalAccess', 'Application.Read.All') |
                    ForEach-Object { @{ id = $_; value = $_; allowedMemberTypes = @('Application') } }
            }) }) | ConvertTo-Json -Depth 24 -Compress
        } -ParameterFilter { $Method -eq 'GET' }
        Mock Invoke-MgGraphRequest { throw 'Unexpected assignment write.' } -ParameterFilter { $Method -eq 'POST' }

        & {
            Set-StrictMode -Version Latest
            { Ensure-GraphAppRoles -PrincipalId 'fixture-principal' } | Should -Throw '*403 fixture assignment read denied*'
        }
        Should -Invoke Invoke-MgGraphRequest -Exactly -Times 0 -ParameterFilter { $Method -eq 'POST' }
    }

    It 'validates an empty Graph page, follows its next link, and rejects an invalid continuation' {
        Mock Invoke-MgGraphRequest {
            if ($Uri -like '*skiptoken*') { return '{"value":[{"id":"fixture-member"}]}' }
            return (@{
                value = @()
                '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups/fixture/members?$skiptoken=fixture'
            }) | ConvertTo-Json -Depth 24 -Compress
        }
        & {
            Set-StrictMode -Version Latest
            @(Get-GraphCollection 'groups/fixture/members').Count | Should -Be 1
        }
        Mock Invoke-MgGraphRequest { '{"value":[],"@odata.nextLink":"https://example.invalid/v1.0/groups/fixture/members"}' }
        { Get-GraphCollection 'groups/fixture/members' } | Should -Throw '*invalid collection continuation*'
        Should -Invoke Invoke-MgGraphRequest -Exactly -Times 0 -ParameterFilter { $Uri -like '*example.invalid*' }
    }


    It 'rejects <Scenario> at the onboarding reader without returning partial rows' -ForEach @(
        @{ Scenario = 'Keys metadata with an explicit null continuation'; Json = '{"Keys":[],"value":[{"id":"first"}],"@odata.nextLink":null}'; Late = $false; Expected = '*invalid collection continuation*' }
        @{ Scenario = 'error plus value'; Json = '{"error":{"code":"FixtureFailure"},"value":[{"id":"first"}]}'; Late = $false; Expected = '*collection error response*' }
        @{ Scenario = 'error plus value on a later page'; Json = '{"error":null,"value":[{"id":"second"}]}'; Late = $true; Expected = '*collection error response*' }
        @{ Scenario = 'duplicate collection property'; Json = '{"value":[],"value":[{"id":"first"}]}'; Late = $false; Expected = '*invalid collection JSON*' }
        @{ Scenario = 'duplicate row property on a later page'; Json = '{"value":[{"id":"wrong","id":"second"}]}'; Late = $true; Expected = '*invalid collection JSON*' }
    ) {
        $script:bootstrapPageJson = $Json
        $script:bootstrapErrorOnLaterPage = $Late
        Mock Invoke-MgGraphRequest {
            $json = if ($script:bootstrapErrorOnLaterPage -and $Uri -notlike '*cursor=fixture') {
                '{"value":[{"id":"first"}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/groups/fixture/members?cursor=fixture"}'
            } else { $script:bootstrapPageJson }
            if ($OutputType -eq 'Json') { return $json }
            return ConvertFrom-Json -InputObject $json -AsHashtable
        }
        $seen = [Collections.Generic.List[object]]::new()
        { Get-GraphCollection 'groups/fixture/members' | ForEach-Object { $seen.Add($_) } } |
            Should -Throw $Expected
        $seen.Count | Should -Be 0
        Should -Invoke Invoke-MgGraphRequest -Exactly -Times $(if ($Late) { 2 } else { 1 }) -ParameterFilter { $Method -eq 'GET' }
        Should -Invoke Invoke-MgGraphRequest -Exactly -Times 0 -ParameterFilter { $Method -ne 'GET' }
    }

    It 'returns complete ordered pages when Keys metadata is present and the terminal nextLink is omitted' {
        Mock Invoke-MgGraphRequest {
            $json = if ($Uri -like '*cursor=fixture') {
                '{"Keys":[],"value":[{"id":"second"}]}'
            } else {
                '{"Keys":[],"value":[{"id":"first"}],"@odata.nextLink":"https://graph.microsoft.com/v1.0/groups/fixture/members?cursor=fixture"}'
            }
            if ($OutputType -eq 'Json') { return $json }
            return ConvertFrom-Json -InputObject $json -AsHashtable
        }
        @(Get-GraphCollection 'groups/fixture/members').id | Should -Be @('first', 'second')
        Should -Invoke Invoke-MgGraphRequest -Exactly -Times 2 -ParameterFilter { $Method -eq 'GET' }
        Should -Invoke Invoke-MgGraphRequest -Exactly -Times 0 -ParameterFilter { $Method -ne 'GET' }
    }

    It 'distinguishes an empty group and an empty passkey exclusion list under inherited strict mode' {
        Mock Invoke-MgGraphRequest { '{"value":[]}' }
        Mock Invoke-Graph { @{ state = 'enabled'; includeTargets = @(@{ id = 'all_users' }); excludeTargets = @() } }
        Mock Set-AzdValue
        $users = @([pscustomobject]@{ id = 'user-1'; userPrincipalName = 'fixture@example.invalid'; displayName = 'Fixture' })
        $group = [pscustomobject]@{ id = 'group-1'; displayName = 'Fixture group' }

        & {
            Set-StrictMode -Version Latest
            { Confirm-EmergencyGroupAdoption -Group $group -Users $users -RequireSelectedMembers } |
                Should -Throw '*does not contain selected emergency user*'
            Confirm-EmergencyGroupAdoption -Group $group -Users $users -IncludeMissingSelectedMembers
            (Assert-PasskeyPolicyApplicable -GroupId $group.id -Users $users).Target.id | Should -Be 'all_users'
        }
        Should -Invoke Set-AzdValue -Exactly -Times 1 -ParameterFilter {
            $Name -eq 'AZD_EMERGENCY_GROUP_MEMBER_COUNT' -and $Value -eq '1'
        }
    }

    It 'distinguishes empty TAP targets from malformed data and denied policy writes' -ForEach @(
        @{ Name = 'empty'; Targets = @(); Denied = $false; Expected = ''; PatchCount = 1 }
        @{ Name = 'already configured'; Targets = @(@{ id = 'group-1' }); Denied = $false; Expected = ''; PatchCount = 0 }
        @{ Name = 'malformed'; Targets = $null; Denied = $false; Expected = '*must contain an array*'; PatchCount = 0 }
        @{ Name = 'denied'; Targets = @(); Denied = $true; Expected = '*403*'; PatchCount = 1 }
    ) {
        $script:tapTargets = $Targets
        $script:tapDenied = $Denied
        Mock Assert-PasskeyPolicyApplicable
        Mock Assert-EmergencySecurityKeys { 'verified-fixture' }
        Mock Test-Interactive { $true }
        Mock Read-Host
        Mock Write-Host
        Mock Invoke-Graph {
            switch ($Method) {
                'GET' {
                    return @{ state = 'enabled'; includeTargets = $script:tapTargets; isUsableOnce = $false
                        minimumLifetimeInMinutes = 10; maximumLifetimeInMinutes = 480 }
                }
                'PATCH' {
                    if ($script:tapDenied) { throw 'HTTP 403 fixture denied' }
                    $Body.ContainsKey('state') | Should -BeFalse
                    $script:tapTargets = $Body.includeTargets
                }
                'POST' { return @{ id = 'fixture-method'; temporaryAccessPass = 'fixture-only' } }
            }
        }
        $users = @([pscustomobject]@{ id = 'user-1'; userPrincipalName = 'fixture@example.invalid' })
        & {
            Set-StrictMode -Version Latest
            if ($Expected) {
                { Invoke-TapOnboarding -GroupId 'group-1' -Users $users } | Should -Throw $Expected
            } else {
                Invoke-TapOnboarding -GroupId 'group-1' -Users $users | Should -Be 'verified-fixture'
            }
        }
        Should -Invoke Invoke-Graph -Exactly -Times $PatchCount -ParameterFilter { $Method -eq 'PATCH' }
        $expectedCreates = if ($Expected) { 0 } else { 1 }
        Should -Invoke Invoke-Graph -Exactly -Times $expectedCreates -ParameterFilter { $Method -eq 'POST' }
        Should -Invoke Invoke-Graph -Exactly -Times $expectedCreates -ParameterFilter { $Method -eq 'DELETE' }
    }

    It 'rejects duplicate resolved emergency users' {
        $users = @(
            [pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111'; userPrincipalName = 'one@contoso.onmicrosoft.com' },
            [pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111'; userPrincipalName = 'two@contoso.onmicrosoft.com' }
        )

        { Assert-DistinctEmergencyUsers -Users $users } |
            Should -Throw '*must resolve to a distinct user*'
    }

    It 'retains additional group members only after exact interactive adoption' {
        $group = [pscustomobject]@{ id = '33333333-3333-3333-3333-333333333333'; displayName = 'Emergency Access Accounts' }
        $users = @(
            [pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111' },
            [pscustomobject]@{ id = '22222222-2222-2222-2222-222222222222' }
        )
        Mock Get-GraphCollection {
            @(
                [pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111'; userPrincipalName = 'one@contoso.onmicrosoft.com' },
                [pscustomobject]@{ id = '22222222-2222-2222-2222-222222222222'; userPrincipalName = 'two@contoso.onmicrosoft.com' },
                [pscustomobject]@{ id = '44444444-4444-4444-4444-444444444444'; userPrincipalName = 'legacy@contoso.onmicrosoft.com' }
            )
        }
        Mock Test-Interactive { $true }
        Mock Read-Host { 'adopt' }
        Mock Set-AzdValue
        Mock Write-Warning
        $expectedState = '11111111-1111-1111-1111-111111111111,22222222-2222-2222-2222-222222222222,44444444-4444-4444-4444-444444444444'
        $expectedHash = [Convert]::ToHexString(
            [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($expectedState))
        ).ToLowerInvariant()

        Confirm-EmergencyGroupAdoption -Group $group -Users $users

        Should -Invoke Set-AzdValue -ParameterFilter {
            $Name -eq 'AZD_EMERGENCY_GROUP_MEMBER_COUNT' -and $Value -eq '3'
        }
        Should -Invoke Set-AzdValue -ParameterFilter {
            $Name -eq 'AZD_ADOPTED_EMERGENCY_GROUP_ID' -and
                $Value -eq '33333333-3333-3333-3333-333333333333'
        }
        Should -Invoke Set-AzdValue -ParameterFilter {
            $Name -eq 'AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH' -and $Value -eq $expectedHash
        }
        Should -Invoke Write-Warning -ParameterFilter { $Message -match 'No members will be removed' }
    }

    It 'fingerprints the expected final membership before managed additions occur' {
        $group = [pscustomobject]@{ id = '33333333-3333-3333-3333-333333333333'; displayName = 'Emergency Access Accounts' }
        $users = @(
            [pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111'; userPrincipalName = 'one@contoso.onmicrosoft.com' },
            [pscustomobject]@{ id = '22222222-2222-2222-2222-222222222222'; userPrincipalName = 'two@contoso.onmicrosoft.com' }
        )
        Mock Get-GraphCollection {
            @([pscustomobject]@{ id = '44444444-4444-4444-4444-444444444444'; userPrincipalName = 'legacy@contoso.onmicrosoft.com' })
        }
        Mock Test-Interactive { $true }
        Mock Read-Host { 'adopt' }
        Mock Set-AzdValue
        Mock Write-Warning
        $expectedState = '11111111-1111-1111-1111-111111111111,22222222-2222-2222-2222-222222222222,44444444-4444-4444-4444-444444444444'
        $expectedHash = [Convert]::ToHexString(
            [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($expectedState))
        ).ToLowerInvariant()

        Confirm-EmergencyGroupAdoption `
            -Group $group `
            -Users $users `
            -IncludeMissingSelectedMembers

        Should -Invoke Set-AzdValue -ParameterFilter {
            $Name -eq 'AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH' -and $Value -eq $expectedHash
        }
    }

    It 'fails external adoption when a selected account is not a group member' {
        $group = [pscustomobject]@{ id = '33333333-3333-3333-3333-333333333333'; displayName = 'Emergency Access Accounts' }
        $users = @(
            [pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111' },
            [pscustomobject]@{ id = '22222222-2222-2222-2222-222222222222' }
        )
        Mock Get-GraphCollection {
            @([pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111' })
        }
        Mock Set-AzdValue

        { Confirm-EmergencyGroupAdoption -Group $group -Users $users -RequireSelectedMembers } |
            Should -Throw '*does not contain selected emergency user*'
        Should -Invoke Set-AzdValue -Times 0
    }

    It 'clears stale adoption when only selected members remain' {
        $env:AZD_ADOPTED_EMERGENCY_GROUP_ID = '33333333-3333-3333-3333-333333333333'
        $env:AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
        $group = [pscustomobject]@{ id = '33333333-3333-3333-3333-333333333333'; displayName = 'Emergency Access Accounts' }
        $users = @([pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111' })
        Mock Get-GraphCollection { @([pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111' }) }
        Mock Set-AzdValue
        Mock Clear-AzdValue

        Confirm-EmergencyGroupAdoption -Group $group -Users $users

        Should -Invoke Clear-AzdValue -ParameterFilter { $Name -eq 'AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH' }
        Should -Invoke Clear-AzdValue -ParameterFilter { $Name -eq 'AZD_ADOPTED_EMERGENCY_GROUP_ID' }
    }

    It 'requires direct passkey-policy applicability' {
        Mock Invoke-Graph {
            [pscustomobject]@{
                state = 'enabled'
                includeTargets = @([pscustomobject]@{ id = 'another-group' })
                excludeTargets = @()
            }
        }

        { Assert-PasskeyPolicyApplicable `
                -GroupId '33333333-3333-3333-3333-333333333333' `
                -Users @([pscustomobject]@{ id = 'user-1'; userPrincipalName = 'one@contoso.onmicrosoft.com' }) } |
            Should -Throw '*does not directly target*'
    }

    It 'rejects a user transitively targeted by a passkey-policy exclusion' {
        Mock Invoke-Graph {
            [pscustomobject]@{
                state = 'enabled'
                includeTargets = @([pscustomobject]@{ id = 'all_users' })
                excludeTargets = @([pscustomobject]@{ id = '44444444-4444-4444-4444-444444444444' })
            }
        }
        Mock Get-GraphCollection {
            @([pscustomobject]@{ id = '44444444-4444-4444-4444-444444444444' })
        }
        $users = @([pscustomobject]@{
            id = '11111111-1111-1111-1111-111111111111'
            userPrincipalName = 'one@contoso.onmicrosoft.com'
        })

        { Assert-PasskeyPolicyApplicable `
                -GroupId '33333333-3333-3333-3333-333333333333' `
                -Users $users } |
            Should -Throw '*excludes emergency account*through group*'
    }

    It 'counts only device-bound passkey methods after policy validation' {
        Mock Assert-PasskeyPolicyApplicable
        Mock Invoke-MgGraphRequest {
            (@{
                value = @(
                    [pscustomobject]@{ id = 'key-1'; passkeyType = 'deviceBound' },
                    [pscustomobject]@{ id = 'key-2'; passkeyType = 'synced' }
                )
            }) | ConvertTo-Json -Depth 24 -Compress
        }
        $users = @([pscustomobject]@{ id = '11111111-1111-1111-1111-111111111111'; userPrincipalName = 'one@contoso.onmicrosoft.com' })

        { Assert-EmergencySecurityKeys -Users $users -GroupId '33333333-3333-3333-3333-333333333333' } |
            Should -Throw '*has 1 device-bound FIDO2 security key*'
    }

    It 'rejects device-bound keys blocked by the applicable passkey profile' {
        Mock Assert-PasskeyPolicyApplicable {
            [pscustomobject]@{
                Policy = [pscustomobject]@{
                    passkeyProfiles = @([pscustomobject]@{
                        id = 'profile-1'
                        passkeyTypes = 'deviceBound'
                        keyRestrictions = [pscustomobject]@{
                            isEnforced = $true
                            enforcementType = 'allow'
                            aaGuids = @('allowed-aaguid')
                        }
                    })
                }
                Target = [pscustomobject]@{ allowedPasskeyProfiles = @('profile-1') }
            }
        }
        Mock Invoke-MgGraphRequest {
            (@{
                value = @(
                    [pscustomobject]@{ id = 'key-1'; passkeyType = 'deviceBound'; aaGuid = 'blocked-aaguid' },
                    [pscustomobject]@{ id = 'key-2'; passkeyType = 'deviceBound'; aaGuid = 'blocked-aaguid' }
                )
            }) | ConvertTo-Json -Depth 24 -Compress
        }
        $users = @([pscustomobject]@{ id = 'user-1'; userPrincipalName = 'one@contoso.onmicrosoft.com' })

        { Assert-EmergencySecurityKeys -Users $users -GroupId 'group-1' } |
            Should -Throw '*has 0 device-bound FIDO2 security key*allowed by its effective passkey profile*'
    }

    It 'changes the drill fingerprint when a registered physical key changes' {
        Mock Assert-PasskeyPolicyApplicable {
            [pscustomobject]@{ Policy = [pscustomobject]@{}; Target = [pscustomobject]@{} }
        }
        $script:secondKeyId = 'key-2'
        Mock Invoke-MgGraphRequest {
            (@{
                value = @(
                    [pscustomobject]@{ id = 'key-1'; passkeyType = 'deviceBound'; aaGuid = 'aaguid-1' },
                    [pscustomobject]@{ id = $script:secondKeyId; passkeyType = 'deviceBound'; aaGuid = 'aaguid-2' }
                )
            }) | ConvertTo-Json -Depth 24 -Compress
        }
        $users = @([pscustomobject]@{ id = 'user-1'; userPrincipalName = 'one@contoso.onmicrosoft.com' })

        $first = Assert-EmergencySecurityKeys -Users $users -GroupId 'group-1'
        $script:secondKeyId = 'replacement-key'
        $second = Assert-EmergencySecurityKeys -Users $users -GroupId 'group-1'

        $first | Should -Not -Be $second
    }

    It 'rejects a duplicated device-bound method instead of counting two keys' {
        Mock Assert-PasskeyPolicyApplicable {
            [pscustomobject]@{ Policy = [pscustomobject]@{}; Target = [pscustomobject]@{} }
        }
        Mock Invoke-MgGraphRequest {
            (@{ value = @(
                @{ id = 'same-method'; passkeyType = 'deviceBound' },
                @{ id = 'same-method'; passkeyType = 'deviceBound' }
            ) }) | ConvertTo-Json -Depth 24 -Compress
        }
        $users = @([pscustomobject]@{ id = 'user-1'; userPrincipalName = 'one@fixture.invalid' })

        { Assert-EmergencySecurityKeys -Users $users -GroupId 'group-1' } |
            Should -Throw '*duplicate FIDO2 authentication method*'
    }

    It 'qualifies distinct device-bound methods across validated Graph pages' {
        Mock Assert-PasskeyPolicyApplicable {
            [pscustomobject]@{ Policy = [pscustomobject]@{}; Target = [pscustomobject]@{} }
        }
        Mock Invoke-MgGraphRequest {
            $page = @{ value = @(@{ id = 'key-1'; passkeyType = 'deviceBound' }) }
            if ($Uri -like '*?cursor=fixture') {
                $page.value[0].id = 'key-2'
            }
            else {
                $page['@odata.nextLink'] = 'https://graph.microsoft.com/v1.0/users/user-1/authentication/fido2Methods?cursor=fixture'
            }
            ConvertTo-Json -InputObject $page -Depth 24 -Compress
        }
        $users = @([pscustomobject]@{ id = 'user-1'; userPrincipalName = 'one@fixture.invalid' })

        Assert-EmergencySecurityKeys -Users $users -GroupId 'group-1' | Should -Match '^[a-f0-9]{64}$'
        Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly -ParameterFilter { $Method -eq 'GET' }
    }

    It 'rejects duplicate methods across otherwise valid pages without attempting a write' {
        Mock Assert-PasskeyPolicyApplicable {
            [pscustomobject]@{ Policy = [pscustomobject]@{}; Target = [pscustomobject]@{} }
        }
        $script:keyPath = 'https://graph.microsoft.com/v1.0/users/user-1/authentication/fido2Methods'
        Mock Invoke-MgGraphRequest {
            $page = @{ value = @(@{ id = 'same-key'; passkeyType = 'deviceBound' }) }
            if ($Uri -eq $script:keyPath) { $page['@odata.nextLink'] = $script:keyPath + '?cursor=fixture' }
            ConvertTo-Json -InputObject $page -Depth 24 -Compress
        }
        $users = @([pscustomobject]@{ id = 'user-1'; userPrincipalName = 'one@fixture.invalid' })

        { Assert-EmergencySecurityKeys -Users $users -GroupId 'group-1' } |
            Should -Throw '*duplicate FIDO2 authentication method*'
        Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly -ParameterFilter { $Method -eq 'GET' }
        Should -Invoke Invoke-MgGraphRequest -Times 0 -Exactly -ParameterFilter { $Method -ne 'GET' }
    }

    It 'rejects <description> after two apparent keys without requesting an untrusted page or attempting a write' -ForEach @(
        @{ description = 'a null continuation'; continuation = $null }
        @{ description = 'a relative continuation'; continuation = '/v1.0/users/user-1/authentication/fido2Methods?cursor=fixture' }
        @{ description = 'a foreign host'; continuation = 'https://example.invalid/v1.0/users/user-1/authentication/fido2Methods?cursor=fixture' }
        @{ description = 'a different account'; continuation = 'https://graph.microsoft.com/v1.0/users/user-2/authentication/fido2Methods?cursor=fixture' }
    ) {
        Mock Assert-PasskeyPolicyApplicable {
            [pscustomobject]@{ Policy = [pscustomobject]@{}; Target = [pscustomobject]@{} }
        }
        $script:continuation = $continuation
        Mock Invoke-MgGraphRequest {
            (@{
                value = @(
                    @{ id = 'key-1'; passkeyType = 'deviceBound' },
                    @{ id = 'key-2'; passkeyType = 'deviceBound' }
                )
                '@odata.nextLink' = $script:continuation
            }) | ConvertTo-Json -Depth 24 -Compress
        }
        $users = @([pscustomobject]@{ id = 'user-1'; userPrincipalName = 'one@fixture.invalid' })

        { Assert-EmergencySecurityKeys -Users $users -GroupId 'group-1' } |
            Should -Throw '*invalid collection continuation*'
        Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly -ParameterFilter { $Method -eq 'GET' }
        Should -Invoke Invoke-MgGraphRequest -Times 0 -Exactly -ParameterFilter { $Method -ne 'GET' }
    }

    It 'rejects <Case> in the Workload entry point before group or policy reconciliation' -ForEach @(
        @{ Case = 'a second page without value'; LateJson = '{"unexpected":"missing value array"}'; Expected = "Microsoft Graph response must contain an array in 'value'." }
        @{ Case = 'a second page with rows and an error'; LateJson = '{"error":{"code":"FixtureFailure"},"value":[{"id":"key-3","passkeyType":"deviceBound"}]}'; Expected = '*collection error response*' }
    ) {
        $script:workloadLatePage = $LateJson
        $workload = $script:bootstrapAst.EndBlock.Statements |
            Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and
                $_.Clauses[0].Item1.Extent.Text -ceq "$('$Phase') -in 'All', 'Workload'" }
        $workload | Should -Not -BeNullOrEmpty
        $workloadText = $workload.Clauses[0].Item2.Extent.Text
        $workloadBody = [scriptblock]::Create($workloadText.Substring(1, $workloadText.Length - 2))
        $names = @('AZD_MANAGE_EMERGENCY_IDENTITIES','AZD_EMERGENCY_USER1_ID','AZD_EMERGENCY_USER2_ID',
            'AZD_ENABLE_LIMITED_EMERGENCY_ACCOUNT','AZURE_WORKLOAD_PRINCIPAL_IDS','AZD_DEPLOYMENT_MODE')
        $old = @{}
        foreach ($name in $names) { $old[$name] = [Environment]::GetEnvironmentVariable($name) }
        try {
            $env:AZD_MANAGE_EMERGENCY_IDENTITIES = 'true'
            $env:AZD_EMERGENCY_USER1_ID = '11111111-1111-4111-8111-111111111111'
            $env:AZD_EMERGENCY_USER2_ID = '22222222-2222-4222-8222-222222222222'
            $env:AZD_ENABLE_LIMITED_EMERGENCY_ACCOUNT = 'false'
            $env:AZURE_WORKLOAD_PRINCIPAL_IDS = 'fixture-principal'
            $env:AZD_DEPLOYMENT_MODE = 'function-scheduled'
            Mock Invoke-Graph {
                $id = ($Path -split '/')[1].Split('?')[0]
                [pscustomobject]@{
                    id = $id; userPrincipalName = "$id@fixture.onmicrosoft.com"; displayName = 'Fixture'
                    accountEnabled = $true; userType = 'Member'; onPremisesSyncEnabled = $false
                }
            } -ParameterFilter { $Method -eq 'GET' }
            Mock Invoke-Graph { throw 'A Graph write was attempted.' } -ParameterFilter { $Method -ne 'GET' }
            Mock Resolve-EmergencyGroup { throw 'Group reconciliation was reached.' }
            Mock Invoke-EmergencyAccessRemediation { throw 'Conditional Access reconciliation was reached.' }
            Mock Invoke-MgGraphRequest {
                if (([uri]$Uri).Query -ceq '?cursor=fixture') { return $script:workloadLatePage }
                (@{
                    value = @(
                        @{ id = 'key-1'; passkeyType = 'deviceBound' },
                        @{ id = 'key-2'; passkeyType = 'deviceBound' }
                    )
                    '@odata.nextLink' = [string]$Uri + '?cursor=fixture'
                }) | ConvertTo-Json -Depth 24 -Compress
            }

            { & $workloadBody } | Should -Throw $Expected
            Should -Invoke Resolve-EmergencyGroup -Times 0 -Exactly
            Should -Invoke Invoke-EmergencyAccessRemediation -Times 0 -Exactly
            Should -Invoke Invoke-Graph -Times 0 -Exactly -ParameterFilter { $Method -ne 'GET' }
            Should -Invoke Invoke-MgGraphRequest -Times 2 -Exactly -ParameterFilter { $Method -eq 'GET' }
        }
        finally {
            foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $old[$name]) }
        }
    }

    It 'fails before creating TAPs when tenant policy requires one-time use' {
        Mock Assert-PasskeyPolicyApplicable
        Mock Test-Interactive { $true }
        Mock Invoke-Graph {
            if ($Method -eq 'GET' -and $Path -match 'TemporaryAccessPass$') {
                return [pscustomobject]@{
                    isUsableOnce = $true
                    minimumLifetimeInMinutes = 10
                    maximumLifetimeInMinutes = 480
                    includeTargets = @()
                }
            }
            throw "Unexpected Graph call: $Method $Path"
        }

        { Invoke-TapOnboarding -Users @([pscustomobject]@{ id = 'user-1' }) -GroupId 'group-1' } |
            Should -Throw '*permits only one-time passes*'
        Should -Invoke Invoke-Graph -Times 0 -ParameterFilter { $Method -eq 'POST' }
    }

    It 'does not mutate TAP policy in a noninteractive terminal' {
        Mock Assert-PasskeyPolicyApplicable
        Mock Test-Interactive { $false }
        Mock Invoke-Graph { throw 'Graph should not be called' }

        { Invoke-TapOnboarding -Users @([pscustomobject]@{ id = 'user-1' }) -GroupId 'group-1' } |
            Should -Throw '*requires an interactive terminal*'
        Should -Invoke Invoke-Graph -Times 0
    }

    It 'requires the operator drill interactively' {
        Mock Test-Interactive { $true }
        Mock Read-Host { 'not-yet' }
        $users = @([pscustomobject]@{ userPrincipalName = 'one@contoso.onmicrosoft.com' })

        { Invoke-EmergencySecurityKeyDrill -Users $users } |
            Should -Throw '*sign-in drill was not confirmed*'
    }
}

Describe 'Authentication lifecycle wiring' {
    BeforeAll {
        $scriptText = Get-Content (Join-Path $PSScriptRoot '..\scripts\Bootstrap-Tenant.ps1') -Raw
        $validateText = Get-Content (Join-Path $PSScriptRoot '..\scripts\Validate-Environment.ps1') -Raw
    }

    It 'validates both identity modes immediately before unconditional reconciliation' {
        $workloadStart = $scriptText.LastIndexOf("if (`$Phase -in 'All', 'Workload')")
        $remediation = $scriptText.IndexOf('Invoke-EmergencyAccessRemediation', $workloadStart)
        $firstManagedGuard = $scriptText.IndexOf("if (`$env:AZD_MANAGE_EMERGENCY_IDENTITIES -eq 'true')", $workloadStart)
        $externalValidation = $scriptText.IndexOf('Resolve-ExternallyManagedEmergencyObjects', $firstManagedGuard)
        $roleMutationGuard = $scriptText.IndexOf(
            "if (`$env:AZD_MANAGE_EMERGENCY_IDENTITIES -eq 'true')",
            $firstManagedGuard + 1
        )

        $firstManagedGuard | Should -BeGreaterThan $workloadStart
        $externalValidation | Should -BeGreaterThan $firstManagedGuard
        $remediation | Should -BeGreaterThan $externalValidation
        $remediation | Should -BeLessThan $roleMutationGuard
    }

    It 'uses stable Graph endpoints for bootstrap TAP operations' {
        $scriptText | Should -Not -Match "TemporaryAccessPass' -Beta"
        $scriptText | Should -Not -Match 'temporaryAccessPassMethods[\s\S]{0,120}-Beta'
    }

    It 'requires both external user IDs for read-only validation' {
        $validateText | Should -Match 'Externally managed emergency identities require AZD_EMERGENCY_USER1_ID and AZD_EMERGENCY_USER2_ID'
        $validateText | Should -Match 'must identify two distinct emergency accounts'
    }

    It 'requires adoption before mutating a supplied managed group' {
        $identityStart = $scriptText.IndexOf("if (`$Phase -in 'All', 'Identities')")
        $preAdoption = $scriptText.IndexOf('-IncludeMissingSelectedMembers', $identityStart)
        $membershipWrite = $scriptText.IndexOf('Add-DirectoryObjectMember "groups/', $identityStart)
        $verification = $scriptText.IndexOf('-RequireSelectedMembers', $membershipWrite)

        $preAdoption | Should -BeGreaterThan $identityStart
        $membershipWrite | Should -BeGreaterThan $preAdoption
        $verification | Should -BeGreaterThan $membershipWrite
    }
}
