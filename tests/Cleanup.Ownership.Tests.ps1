Describe 'Exact cleanup ownership readback' {
    BeforeAll {
        # Run both entry points and the real CA helper in an isolated runspace.
        # All provider and environment CLI commands are synthetic.
        $scripts = Join-Path $TestDrive scripts
        $shared = Join-Path $TestDrive src/functions/shared
        New-Item -ItemType Directory -Path $scripts, $shared -Force | Out-Null
        foreach ($file in 'Cleanup.Guards.psm1', 'EmergencyAccess.GraphCollections.psm1', 'Pre-Down.ps1', 'Remove-TenantObjects.ps1') {
            Copy-Item "$PSScriptRoot/../scripts/$file" $scripts
        }
        Set-Content "$scripts/Tenant.Guards.psm1" 'function Assert-AzdTenantContext {}'
        Copy-Item "$PSScriptRoot/../src/functions/shared/EmergencyAccess.Remediation.psm1" $shared
        Set-Content "$scripts/EmergencyAccess.GraphAuthentication.psm1" @'
function Connect-EmergencyAccessGraph {
    @{ tenantId = $env:AZURE_TENANT_ID; account = 'test@example.invalid'; probeSucceeded = $true }
}
'@
        $fixture = {
            param($scripts, $case)
            $ErrorActionPreference = 'Stop'
            function az { $global:LASTEXITCODE = 0; 'fixture' }
            function azd {
                $case.calls.Add("clear $($args[2])")
                $global:LASTEXITCODE = 0
            }
            function Get-MgContext {
                @{
                    TenantId = $case.tenant
                    Account = $case.account
                    Environment = $case.cloud
                    AuthType = 'Delegated'
                    Scopes = @('Policy.ReadWrite.AuthenticationMethod')
                }
            }
            function New-Response($uri, $status, $body) {
                $response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$status)
                $response.RequestMessage = [Net.Http.HttpRequestMessage]::new('GET', $uri)
                $response.Content = [Net.Http.StringContent]::new($body)
                $response
            }
            function Start-Sleep {
                if ($case.driftOnRetry) { $case.tenant = $case.other }
            }
            function Invoke-MgGraphRequest {
                param($Method, $Uri, $OutputType, $Body, [switch]$SkipHttpErrorCheck)
                $case.calls.Add("$Method $Uri")
                if ($Uri.EndsWith('/policies')) {
                    if ($case.policy) { return @{value = @($case.policy)} }
                    return @{value = @()}
                }
                if ($case.afterDelete -and $Method -eq 'PATCH') {
                    $case.rollbackWrites++
                    if ($case.driftOnRetry) { throw 'HTTP 503' }
                }
                if ($Uri -like '*/conditionalAccess/policies/*') {
                    if ($Method -eq 'PATCH') {
                        $case.policy.conditions.users.excludeGroups = ($Body | ConvertFrom-Json -AsHashtable).conditions.users.excludeGroups
                    }
                    elseif ($case.afterDelete) {
                        $case.rollbackReads++
                        if ($case.rollbackReads -eq $case.wrongPolicyRead) { $case.policy.id = $case.other }
                        if ($case.rollbackReads -eq $case.driftRead) { $case.tenant = $case.other }
                    }
                    return $case.policy
                }
                if ($Uri.EndsWith('/TemporaryAccessPass')) {
                    if ($Method -eq 'GET' -and $case.flipOnRollbackRead -and $case.afterDelete) {
                        $case[$case.flipOnRollbackRead] = $case.other
                    }
                    if ($Method -eq 'PATCH' -and $case.afterDelete) {
                        $case.rollbackPatchTenant = $case.tenant
                    }
                    if ($Method -eq 'PATCH') {
                        $case.targets = ($Body | ConvertFrom-Json -AsHashtable).includeTargets
                    }
                    return @{includeTargets = $case.targets}
                }
                if ($Method -eq 'DELETE') {
                    $case.afterDelete = $true
                    if ($case.deleteStatus) {
                        $response = New-Response ($Uri + $case.deleteSuffix) $case.deleteStatus '{}'
                        $response.RequestMessage.Method = [Net.Http.HttpMethod]::Delete
                        throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('fixture', $response)
                    }
                    if ($case.failedDelete) { throw 'HTTP 404 Request_ResourceNotFound' }
                    return
                }
                if ($case.changeContext) { $case.tenant = $case.other }
                if ($case.readError) { throw 'HTTP 404 Request_ResourceNotFound' }
                if ($case.noResponse) { return }
                if ($case.present -eq $Uri) { return New-Response $Uri 200 '{}' }
                New-Response ($Uri + $case.suffix) $case.status $case.body
            }
            function Invoke-RestMethod {
                param($Method, $Uri)
                $case.calls.Add("$Method $Uri")
                if ($case.failedDelete) {
                    $response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::NotFound)
                    throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('fixture', $response)
                }
            }
            function Invoke-WebRequest {
                param($Method, $Uri, [switch]$SkipHttpErrorCheck)
                $case.calls.Add("$Method $Uri")
                if ($Uri -match '/subscriptions/[^/]+\?') {
                    $json = $case.subscription | ConvertTo-Json -Compress
                    return @{BaseResponse = New-Response $Uri 200 $json; Content = $json}
                }
                if ($case.present -eq $Uri) { return @{BaseResponse = New-Response $Uri 200 '{}'; Content = '{}'} }
                @{BaseResponse = New-Response ($Uri + $case.suffix) $case.status $case.body; Content = $case.body}
            }

            $saved = @{}
            try {
                foreach ($key in $case.env.Keys) {
                    $saved[$key] = [Environment]::GetEnvironmentVariable($key)
                    [Environment]::SetEnvironmentVariable($key, $case.env[$key])
                }
                if ($case.preDown) { & "$scripts/Pre-Down.ps1" }
                else { & "$scripts/Remove-TenantObjects.ps1" -DeleteObjectsCreatedByThisEnvironment -Confirm:$false }
            }
            catch { $case.failure = $_.Exception.Message }
            finally {
                foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
            }
        }
        function Invoke-Fixture {
            $shell = [powershell]::Create()
            try {
                $shell.AddScript($fixture.ToString()).AddArgument($scripts).AddArgument($case).Invoke() | Out-Null
                $shell.Streams.Error | Should -BeNullOrEmpty
            }
            finally { $shell.Dispose() }
        }
        $id = '11111111-1111-1111-1111-111111111111'
        $other = '22222222-2222-2222-2222-222222222222'
        $tenant = '33333333-3333-3333-3333-333333333333'
        $sub = '44444444-4444-4444-4444-444444444444'
        $graph = 'https://graph.microsoft.com/v1.0'
        $rule = "/subscriptions/$sub/resourceGroups/rg/providers/Microsoft.OperationalInsights/workspaces/law/providers/Microsoft.SecurityInsights/alertRules/$id"
        $arm = "https://management.azure.com${rule}?api-version=2024-01-01-preview"
        $scope = "https://management.azure.com/subscriptions/${sub}?api-version=2022-12-01"
    }

    BeforeEach {
        $case = @{
            tenant = $tenant
            account = 'test@example.invalid'
            cloud = 'Global'
            other = $other
            calls = [Collections.Generic.List[string]]::new()
            status = 404
            body = '{"error":{"code":"Request_ResourceNotFound","message":"absent","innerError":{"request-id":"synthetic"}}}'
            targets = @()
            env = @{
                AZURE_TENANT_ID = $tenant
                AZURE_SUBSCRIPTION_ID = $sub
                AZD_OWNED_ADMINISTRATIVE_UNIT_ID = $null
                AZD_OWNED_EMERGENCY_GROUP_ID = $null
                AZD_OWNED_EMERGENCY_USER1_ID = $null
                AZD_OWNED_EMERGENCY_USER2_ID = $null
                AZD_OWNED_EMERGENCY_USER3_ID = $null
                AZD_OWNED_FUNCTION_AUTH_CLIENT_ID = $null
                AZD_OWNED_SENTINEL_AUTOMATION_RULE_ID = $null
                AZD_OWNED_SENTINEL_ALERT_RULE_ID = $null
                AZD_OWNED_SENTINEL_NOTIFICATION_AUTOMATION_RULE_ID = $null
                AZD_OWNED_SENTINEL_SIGNIN_RULE_ID = $null
                AZD_OWNED_SENTINEL_ADMIN_ACTIVITY_RULE_ID = $null
                AZD_OWNED_SENTINEL_ACCOUNT_CHANGE_RULE_ID = $null
                AZD_OWNED_SENTINEL_ACTIVITY_READER_ROLE_ASSIGNMENT_ID = $null
            }
        }
    }

    Context 'Tenant cleanup' {
        BeforeEach {
            $case.env.AZD_OWNED_EMERGENCY_USER1_ID = $id
            $case.env.AZD_EMERGENCY_USER1_ID = $id
        }
        It 'retains user, UPN and drill evidence on <reason>' -ForEach @(
            @{reason = 'still present'; change = @{status = 200}}
            @{reason = 'ACK only'; change = @{noResponse = $true}}
            @{reason = 'message-only 404'; change = @{readError = $true}}
            @{reason = 'wrong returned URI'; change = @{suffix = '/other'}}
            @{reason = 'changed tenant'; change = @{changeContext = $true}}
            @{reason = 'forbidden'; change = @{status = 403}}
            @{reason = 'malformed body'; change = @{body = '{'}}
            @{reason = 'duplicate code'; change = @{body = '{"error":{"code":"bad","code":"Request_ResourceNotFound","message":"absent"}}'}}
            @{reason = 'conflicting target'; change = @{body = '{"error":{"code":"Request_ResourceNotFound","message":"absent","target":"other"}}'}}
            @{reason = 'conflicting inner error'; change = @{body = '{"error":{"code":"Request_ResourceNotFound","message":"absent","innerError":{"code":"Forbidden"}}}'}}
            @{reason = 'hidden target'; change = @{body = '{"error":{"code":"Request_ResourceNotFound","message":"absent","Target":"other"}}'}}
            @{reason = 'mixed evidence'; change = @{body = '{"error":{"code":"Request_ResourceNotFound","message":"absent"},"id":"present"}'}}
            @{reason = 'invalid message'; change = @{body = '{"error":{"code":"Request_ResourceNotFound","message":[]}}'}}
        ) {
            foreach ($key in $change.Keys) { $case[$key] = $change[$key] }
            Invoke-Fixture
            $case.failure | Should -Not -BeNullOrEmpty
            $case.calls | Should -Be @("DELETE $graph/users/$id", "GET $graph/users/$id")
        }
        It 'only clears the independently verified object on partial success' {
            $case.env.AZD_ADMINISTRATIVE_UNIT_ID = $other
            $case.env.AZD_OWNED_ADMINISTRATIVE_UNIT_ID = $other
            $case.present = "$graph/users/$id"
            Invoke-Fixture
            $case.failure | Should -Not -BeNullOrEmpty
            $case.calls | Should -Be @(
                "DELETE $graph/directory/administrativeUnits/$other", "GET $graph/directory/administrativeUnits/$other",
                'clear AZD_OWNED_ADMINISTRATIVE_UNIT_ID', 'clear AZD_ADMINISTRATIVE_UNIT_ID',
                "DELETE $graph/users/$id", "GET $graph/users/$id"
            )
        }
        It 'clears the exact user and related evidence after verified absence' {
            Invoke-Fixture
            $case.failure | Should -BeNullOrEmpty
            $case.calls | Should -Be @(
                "DELETE $graph/users/$id", "GET $graph/users/$id",
                'clear AZD_OWNED_EMERGENCY_USER1_ID', 'clear AZD_EMERGENCY_USER1_ID',
                'clear AZD_ONBOARDED_EMERGENCY_USER_IDS', 'clear AZD_SECURITY_KEY_DRILL_FINGERPRINT',
                'clear AZD_EMERGENCY_USER1_UPN'
            )
        }
        It 'skips mismatched and malformed IDs without requests' {
            $case.env.AZD_EMERGENCY_USER1_ID = $other
            $case.env.AZD_OWNED_EMERGENCY_USER2_ID = " $id"
            $case.env.AZD_EMERGENCY_USER2_ID = " $id"
            Invoke-Fixture
            $case.failure | Should -BeNullOrEmpty
            $case.calls.Count | Should -Be 0
        }

        It 'blocks TAP rollback after a change to <field> during the rollback read' -ForEach @(
            @{field = 'tenant'}
            @{field = 'account'}
            @{field = 'cloud'}
        ) {
            $case.env.AZD_OWNED_EMERGENCY_GROUP_ID = $other
            $case.env.AZD_EMERGENCY_GROUP_ID = $other
            $case.targets = @(@{id = $other; targetType = 'group'; isRegistrationRequired = $false})
            $case.present = "$graph/groups/$other"
            $case.flipOnRollbackRead = $field
            Invoke-Fixture
            $case.failure | Should -Match 'ownership retained.*rollback was incomplete'
            $case.rollbackPatchTenant | Should -BeNullOrEmpty
            $case.calls -like 'clear *' | Should -BeNullOrEmpty
            @($case.calls -like 'PATCH */TemporaryAccessPass').Count | Should -Be 1
        }

        It 'checks the TAP context again before an existing transient retry' {
            $case.env.AZD_OWNED_EMERGENCY_GROUP_ID = $other
            $case.env.AZD_EMERGENCY_GROUP_ID = $other
            $case.targets = @(@{id = $other; targetType = 'group'; isRegistrationRequired = $false})
            $case.present = "$graph/groups/$other"
            $case.driftOnRetry = $true
            Invoke-Fixture
            $case.failure | Should -Match 'rollback was incomplete'
            $case.rollbackWrites | Should -Be 1
            $case.calls -like 'clear *' | Should -BeNullOrEmpty
        }

        It 'guards CA rollback for <path>' -ForEach @(
            @{path = 'direct read drift'; include = 'None'; drift = 1; retry = $false; writes = 0}
            @{path = 'delegated last read drift'; include = 'All'; drift = 3; retry = $false; writes = 0}
            @{path = 'delegated retry drift'; include = 'All'; drift = 0; retry = $true; writes = 1}
            @{path = 'delegated verification drift'; include = 'All'; drift = 4; retry = $false; writes = 1}
            @{path = 'stable delegated'; include = 'All'; drift = 0; retry = $false; writes = 1}
            @{path = 'stable direct'; include = 'None'; drift = 0; retry = $false; writes = 1}
        ) {
            $case.env.AZD_OWNED_EMERGENCY_GROUP_ID = $other
            $case.env.AZD_EMERGENCY_GROUP_ID = $other
            $case.policy = @{id = $sub; state = 'enabled'; conditions = @{users = @{
                includeUsers = @($include); excludeGroups = @($id, $other)
            }}}
            $case.present = "$graph/groups/$other"
            $case.driftRead = $drift
            $case.driftOnRetry = $retry
            $case.rollbackWrites = 0
            Invoke-Fixture
            $case.failure | Should -Match 'ownership retained'
            $case.calls -like 'clear *' | Should -BeNullOrEmpty
            $case.rollbackWrites | Should -Be $writes
            $case.policy.state | Should -Be 'enabled'
            if ($drift -or $retry) {
                $case.failure | Should -Match 'rollback was incomplete'
                $case.tenant | Should -Be $other
            }
            else {
                $case.failure | Should -Not -Match 'incomplete'
                $case.policy.conditions.users.excludeGroups | Should -Be @($id, $other)
                $case.calls[-1] | Should -Be "GET $graph/identity/conditionalAccess/policies/$sub"
            }
        }

        It 'rejects a different policy at rollback read <read>' -ForEach @(
            @{read = 1}
            @{read = 2}
            @{read = 3}
            @{read = 4}
        ) {
            $case.env.AZD_OWNED_EMERGENCY_GROUP_ID = $other
            $case.env.AZD_EMERGENCY_GROUP_ID = $other
            $case.policy = @{id = $sub; conditions = @{users = @{
                includeUsers = @('All'); excludeGroups = @($id, $other)
            }}}
            $case.present = "$graph/groups/$other"
            $case.wrongPolicyRead = $read
            $case.rollbackWrites = 0
            Invoke-Fixture
            $case.failure | Should -Match 'ownership retained.*rollback was incomplete'
            $case.calls -like 'clear *' | Should -BeNullOrEmpty
            $case.rollbackWrites | Should -Be ([int]($read -eq 4))
        }

        It 'also reconciles an already-absent exact administrative unit' {
            $case.env.AZD_OWNED_EMERGENCY_USER1_ID = $null
            $case.env.AZD_ADMINISTRATIVE_UNIT_ID = $other
            $case.env.AZD_OWNED_ADMINISTRATIVE_UNIT_ID = $other
            $case.deleteStatus = 404
            Invoke-Fixture
            $case.failure | Should -BeNullOrEmpty
            $case.calls | Should -Be @(
                "DELETE $graph/directory/administrativeUnits/$other", "GET $graph/directory/administrativeUnits/$other",
                'clear AZD_OWNED_ADMINISTRATIVE_UNIT_ID', 'clear AZD_ADMINISTRATIVE_UNIT_ID'
            )
        }
        It 'reconciles an exact structured DELETE 404 after prior lost read = <lost>' -ForEach @(
            @{lost = $false}
            @{lost = $true}
        ) {
            if ($lost) {
                $case.readError = $true
                Invoke-Fixture
                $case.failure | Should -Not -BeNullOrEmpty
                $case.calls | Should -Be @("DELETE $graph/users/$id", "GET $graph/users/$id")
                $case.calls.Clear()
                $case.failure = $null
                $case.readError = $false
            }
            $case.deleteStatus = 404
            $case.body = @{error = @{code = 'Request_ResourceNotFound'; message = 'absent'; target = $id}} | ConvertTo-Json
            Invoke-Fixture
            $case.failure | Should -BeNullOrEmpty
            $case.calls | Should -Be @(
                "DELETE $graph/users/$id", "GET $graph/users/$id",
                'clear AZD_OWNED_EMERGENCY_USER1_ID', 'clear AZD_EMERGENCY_USER1_ID',
                'clear AZD_ONBOARDED_EMERGENCY_USER_IDS', 'clear AZD_SECURITY_KEY_DRILL_FINGERPRINT',
                'clear AZD_EMERGENCY_USER1_UPN'
            )
        }
        It 'retains ownership for <reason> on DELETE' -ForEach @(
            @{reason = 'message only'; change = @{failedDelete = $true}}
            @{reason = 'forbidden'; change = @{deleteStatus = 403}}
            @{reason = 'wrong URI'; change = @{deleteStatus = 404; deleteSuffix = '/other'}}
        ) {
            foreach ($key in $change.Keys) { $case[$key] = $change[$key] }
            Invoke-Fixture
            $case.failure | Should -Not -BeNullOrEmpty
            $case.calls | Should -Be "DELETE $graph/users/$id"
        }
        It 'retains ownership after a structured DELETE 404 with <reason>' -ForEach @(
            @{reason = 'unavailable GET'; change = @{noResponse = $true}}
            @{reason = 'wrong tenant'; change = @{changeContext = $true}}
            @{reason = 'forbidden GET'; change = @{status = 403}}
            @{reason = 'still present'; change = @{status = 200}}
            @{reason = 'message-only GET'; change = @{readError = $true}}
            @{reason = 'wrong target'; change = @{body = '{"error":{"code":"Request_ResourceNotFound","target":"other","message":"absent"}}'}}
        ) {
            $case.deleteStatus = 404
            foreach ($key in $change.Keys) { $case[$key] = $change[$key] }
            Invoke-Fixture
            $case.failure | Should -Not -BeNullOrEmpty
            $case.calls | Should -Be @("DELETE $graph/users/$id", "GET $graph/users/$id")
        }
        It 'clears group ownership after a failed DELETE only with independent scoped absence' {
            $case.env.AZD_OWNED_EMERGENCY_USER1_ID = $null
            $case.env.AZD_OWNED_EMERGENCY_GROUP_ID = $other
            $case.env.AZD_EMERGENCY_GROUP_ID = $other
            $case.failedDelete = $true
            Invoke-Fixture
            $case.failure | Should -BeNullOrEmpty
            $case.calls[2..4] | Should -Be @(
                "DELETE $graph/groups/$other", "GET $graph/groups/$other", 'clear AZD_OWNED_EMERGENCY_GROUP_ID'
            )
        }
        It 'keeps group ownership and restores the recorded TAP target on <reason>' -ForEach @(
            @{reason = 'ACK with group present'; failed = $false}
            @{reason = 'unconfirmed DELETE and message-only 404'; failed = $true}
        ) {
            $case.env.AZD_OWNED_EMERGENCY_GROUP_ID = $other
            $case.env.AZD_EMERGENCY_GROUP_ID = $other
            $case.targets = @(@{id = $other; targetType = 'group'; isRegistrationRequired = $false})
            $case.failedDelete = $failed
            $case.readError = $failed
            $case.present = "$graph/groups/$other"
            Invoke-Fixture
            $case.failure | Should -Match 'ownership retained'
            $case.targets[0].id | Should -Be $other
            $case.calls -like 'clear *' | Should -BeNullOrEmpty
            $case.calls -like 'DELETE *' | Should -Be "DELETE $graph/groups/$other"
            $case.calls -like "GET $graph/groups/*" | Should -Be "GET $graph/groups/$other"
            @($case.calls -like 'PATCH */TemporaryAccessPass').Count | Should -Be 2
        }
    }

    Context 'Pre-Down workspace' {
        BeforeEach {
            $case.preDown = $true
            $case.env.AZD_SENTINEL_WORKSPACE_SUBSCRIPTION_ID = $sub
            $case.env.AZURE_SUBSCRIPTION_ID = $other
            $case.env.AZD_SENTINEL_WORKSPACE_RESOURCE_GROUP = 'rg'
            $case.env.AZD_SENTINEL_WORKSPACE_NAME = 'law'
            $case.env.AZD_OWNED_SENTINEL_ALERT_RULE_ID = $rule
            $case.env.AZD_SENTINEL_ALERT_RULE_ID = $rule
            $case.subscription = @{id = "/subscriptions/$sub"; subscriptionId = $sub; tenantId = $tenant; state = 'Enabled'}
            $case.body = '{"error":{"code":"ResourceNotFound","message":"absent"}}'
        }
        It 'requires scoped GET after DELETE even for already absent = <absent>' -ForEach @(
            @{absent = $false}
            @{absent = $true}
        ) {
            $case.failedDelete = $absent
            Invoke-Fixture
            $case.failure | Should -BeNullOrEmpty
            $case.calls | Should -Be @(
                "GET $scope", "DELETE $arm", "GET $arm", 'clear AZD_OWNED_SENTINEL_ALERT_RULE_ID',
                'clear AZD_PROVISIONED_MODE', 'clear AZD_SENTINEL_TEAMS_AUTHORIZED'
            )
        }
        It 'checks subscription before each delete and preserves both role IDs on partial failure' {
            $role = $rule.Replace('Microsoft.SecurityInsights/alertRules', 'Microsoft.Authorization/roleAssignments')
            $case.env.AZD_OWNED_SENTINEL_ACTIVITY_READER_ROLE_ASSIGNMENT_ID = $role
            $case.env.AZD_SENTINEL_ACTIVITY_READER_ROLE_ASSIGNMENT_ID = $role
            $roleUri = "https://management.azure.com${role}?api-version=2022-04-01"
            $case.present = $roleUri
            Invoke-Fixture
            $case.failure | Should -Not -BeNullOrEmpty
            $case.calls | Should -Be @(
                "GET $scope", "DELETE $arm", "GET $arm", 'clear AZD_OWNED_SENTINEL_ALERT_RULE_ID',
                "GET $scope", "DELETE $roleUri", "GET $roleUri"
            )
        }
        It 'rejects a different or disabled subscription before deletion for <field>' -ForEach @(
            @{field = 'state'; value = 'Disabled'}
            @{field = 'tenantId'; value = 'other'}
            @{field = 'subscriptionId'; value = 'other'}
        ) {
            $case.subscription[$field] = $value
            Invoke-Fixture
            $case.failure | Should -Not -BeNullOrEmpty
            $case.calls | Should -Be "GET $scope"
        }
        It 'refuses mismatched deterministic IDs' {
            $case.env.AZD_SENTINEL_ALERT_RULE_ID = $rule.Replace($id, $other)
            Invoke-Fixture
            $case.failure | Should -Match 'deterministic'
            $case.calls.Count | Should -Be 0
        }
        It 'keeps rule and mode on <reason>' -ForEach @(
            @{reason = 'still present'; change = @{status = 200}}
            @{reason = 'pending'; change = @{status = 202}}
            @{reason = 'different scope'; change = @{suffix = '&other=1'}}
            @{reason = 'missing parent'; change = @{body = '{"error":{"code":"ResourceGroupNotFound","message":"absent"}}'}}
            @{reason = 'malformed error'; change = @{body = '{"error":null}'}}
            @{reason = 'ambiguous code'; change = @{body = '{"error":{"code":"ResourceNotFound","Code":"denied","message":"absent"}}'}}
            @{reason = 'DELETE 404 alone'; change = @{failedDelete = $true; status = 403}}
        ) {
            foreach ($key in $change.Keys) { $case[$key] = $change[$key] }
            Invoke-Fixture
            $case.failure | Should -Not -BeNullOrEmpty
            $case.calls | Should -Be @("GET $scope", "DELETE $arm", "GET $arm")
        }
    }

    Context 'Pre-Down application' {
        BeforeEach {
            $case.preDown = $true
            $case.env.AZD_FUNCTION_AUTH_CLIENT_ID = $sub
            $case.env.AZD_OWNED_FUNCTION_AUTH_CLIENT_ID = $sub
            $case.env.AZD_OWNED_FUNCTION_AUTH_APPLICATION_OBJECT_ID = $id
            $case.env.AZD_OWNED_FUNCTION_AUTH_SERVICE_PRINCIPAL_ID = $other
        }
        It 'clears app records only after both GETs confirm exact absence' {
            Invoke-Fixture
            $case.failure | Should -BeNullOrEmpty
            $case.calls[0..4] | Should -Be @(
                "DELETE $graph/servicePrincipals/$other", "GET $graph/servicePrincipals/$other",
                "DELETE $graph/applications/$id", "GET $graph/applications/$id", 'clear AZD_FUNCTION_AUTH_CLIENT_ID'
            )
        }
        It 'keeps the entire record when application readback is unverified' {
            $case.present = "$graph/applications/$id"
            Invoke-Fixture
            $case.failure | Should -Not -BeNullOrEmpty
            $case.calls | Should -Be @(
                "DELETE $graph/servicePrincipals/$other", "GET $graph/servicePrincipals/$other",
                "DELETE $graph/applications/$id", "GET $graph/applications/$id"
            )
        }
        It 'does not continue past an unverified service principal' {
            $case.noResponse = $true
            Invoke-Fixture
            $case.failure | Should -Not -BeNullOrEmpty
            $case.calls | Should -Be @("DELETE $graph/servicePrincipals/$other", "GET $graph/servicePrincipals/$other")
        }
    }
}
