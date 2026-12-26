#Requires -Version 7.6

[CmdletBinding()]
param(
    [ValidateSet('All', 'Identities', 'Workload')]
    [string] $Phase = 'All'
)

$ErrorActionPreference = 'Stop'
$graphRoot = 'https://graph.microsoft.com'
Import-Module "$PSScriptRoot\Tenant.Guards.psm1" -Force
Import-Module "$PSScriptRoot\EmergencyAccess.GraphAuthentication.psm1" -Force
Import-Module "$PSScriptRoot\EmergencyAccess.GraphCollections.psm1" -Force
Import-Module "$PSScriptRoot\..\src\functions\shared\EmergencyAccess.Remediation.psm1" -Force
Assert-AzdTenantContext

function Test-Interactive {
    return -not ($env:CI -or $env:AZD_NON_INTERACTIVE -eq 'true' -or [Console]::IsInputRedirected)
}

function Invoke-Graph {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PATCH', 'DELETE')]
        [string] $Method,
        [Parameter(Mandatory)]
        [string] $Path,
        [object] $Body,
        [switch] $Beta
    )

    $version = if ($Beta) { 'beta' } else { 'v1.0' }
    $parameters = @{
        Method = $Method
        Uri = "$graphRoot/$version/$($Path.TrimStart('/'))"
        ContentType = 'application/json'
        ErrorAction = 'Stop'
    }
    if ($null -ne $Body) {
        $parameters.Body = $Body | ConvertTo-Json -Depth 20 -Compress
    }
    try {
        Invoke-MgGraphRequest @parameters
    }
    catch {
        $response = Get-EmergencyAccessGraphField -Response $_.Exception -Name 'Response'
        $status = Get-EmergencyAccessGraphField -Response $response -Name 'StatusCode'
        if ($null -eq $status) { throw }
        throw "Microsoft Graph $Method $Path failed with HTTP $([int]$status). $($_.Exception.Message)"
    }
}

function Set-AzdValue {
    param([string] $Name, [string] $Value)
    & azd env set $Name $Value | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to persist resolved object ID in $Name."
    }
    [Environment]::SetEnvironmentVariable($Name, $Value)
}

function Clear-AzdValue {
    param([Parameter(Mandatory)][string] $Name)
    & azd env set $Name '' | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to clear $Name."
    }
    [Environment]::SetEnvironmentVariable($Name, $null)
}

function Assert-OwnedObjectNotReplaced {
    param(
        [Parameter(Mandatory)][string] $OwnershipName,
        [Parameter(Mandatory)][string] $CurrentId
    )

    $ownedId = [Environment]::GetEnvironmentVariable($OwnershipName)
    if ($ownedId -and $ownedId -ne $CurrentId) {
        throw "$OwnershipName records exact-owned object '$ownedId', but configuration now selects '$CurrentId'. Run the explicit tenant cleanup while the owned ID is still selected, or use a new azd environment; refusing to strand a privileged emergency object."
    }
}

function New-DiscardedPassword {
    $bytes = [byte[]]::new(48)
    [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    $random = [Convert]::ToBase64String($bytes)
    return "A9!$random"
}

function Resolve-EmergencyUser {
    param(
        [Parameter(Mandatory)]
        [ValidateSet(1, 2, 3)]
        [int] $Number
    )

    $idName = "AZD_EMERGENCY_USER${Number}_ID"
    $upnName = "AZD_EMERGENCY_USER${Number}_UPN"
    $id = [Environment]::GetEnvironmentVariable($idName)
    $upn = [Environment]::GetEnvironmentVariable($upnName)

    if ($id) {
        Assert-OwnedObjectNotReplaced "AZD_OWNED_EMERGENCY_USER${Number}_ID" $id
        $user = Invoke-Graph GET "users/${id}?`$select=id,userPrincipalName,displayName"
        return $user
    }
    if ($upn) {
        $encodedUpn = [Uri]::EscapeDataString($upn)
        $user = Invoke-Graph GET "users/${encodedUpn}?`$select=id,userPrincipalName,displayName"
        Assert-OwnedObjectNotReplaced "AZD_OWNED_EMERGENCY_USER${Number}_ID" $user.id
        Set-AzdValue $idName $user.id
        return $user
    }

    $domain = $env:AZD_EMERGENCY_DOMAIN
    $upn = "emergency-access-$Number@$domain"
    try {
        $existing = Invoke-Graph GET "users/$([Uri]::EscapeDataString($upn))?`$select=id,userPrincipalName,displayName"
        Assert-OwnedObjectNotReplaced "AZD_OWNED_EMERGENCY_USER${Number}_ID" $existing.id
        Set-AzdValue $idName $existing.id
        Set-AzdValue $upnName $existing.userPrincipalName
        return $existing
    }
    catch {
        if ($_.Exception.Message -notmatch 'HTTP 404') {
            throw
        }
    }

    $password = New-DiscardedPassword
    try {
        $user = Invoke-Graph POST 'users' @{
            accountEnabled = $true
            displayName = "Emergency Access $Number"
            mailNickname = "emergency-access-$Number"
            userPrincipalName = $upn
            passwordProfile = @{
                forceChangePasswordNextSignIn = $true
                password = $password
            }
        }
    }
    finally {
        $password = $null
    }
    Set-AzdValue $idName $user.id
    Set-AzdValue $upnName $user.userPrincipalName
    Set-AzdValue "AZD_OWNED_EMERGENCY_USER${Number}_ID" $user.id
    Write-Host "Created $($user.userPrincipalName). Its generated initial password was intentionally discarded and cannot be recovered."
    return $user
}

function Assert-EmergencyUserSuitable {
    param([Parameter(Mandatory)][object] $User)

    $current = Invoke-Graph GET "users/$($User.id)?`$select=id,userPrincipalName,displayName,accountEnabled,userType,onPremisesSyncEnabled"
    if ($current.accountEnabled -ne $true) {
        throw "Emergency account '$($current.userPrincipalName)' must be enabled before it can be managed."
    }
    if ($current.userType -ne 'Member') {
        throw "Emergency account '$($current.userPrincipalName)' must be an internal member account, not userType '$($current.userType)'."
    }
    if ($current.onPremisesSyncEnabled -eq $true) {
        throw "Emergency account '$($current.userPrincipalName)' is synchronized from on-premises. Use a cloud-only account."
    }
    if ($current.userPrincipalName -notmatch '@[^@]+\.onmicrosoft\.com$') {
        throw "Emergency account '$($current.userPrincipalName)' must use the tenant's onmicrosoft.com domain."
    }
    return $current
}

function Assert-DistinctEmergencyUsers {
    param([Parameter(Mandatory)][object[]] $Users)

    $duplicates = @($Users | Group-Object id | Where-Object Count -gt 1)
    if ($duplicates.Count -gt 0) {
        $duplicateDescriptions = $duplicates | ForEach-Object {
            $names = @($_.Group.userPrincipalName) -join ', '
            "object ID '$($_.Name)' ($names)"
        }
        throw "Every emergency-account slot must resolve to a distinct user. Duplicate $($duplicateDescriptions -join '; ')."
    }
}

function Get-GraphCollection {
    param(
        [Parameter(Mandatory)][string] $Path,
        [string[]] $IdentityProperties = @('id')
    )

    $items = [Collections.Generic.List[object]]::new()
    $initialUri = [uri]"$graphRoot/v1.0/$($Path.TrimStart('/'))"
    $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $nextLink = $initialUri.AbsoluteUri
    $jsonOptions = [System.Text.Json.JsonDocumentOptions]::new()
    $jsonOptions.AllowDuplicateProperties = $false
    $jsonOptions.MaxDepth = 1024
    while ($null -ne $nextLink) {
        $pageUri = $null
        if ($nextLink -isnot [string] -or
            -not [uri]::TryCreate($nextLink, [UriKind]::Absolute, [ref]$pageUri) -or
            $pageUri.Scheme -cne 'https' -or $pageUri.Authority -ine $initialUri.Authority -or
            $pageUri.UserInfo -or $pageUri.Fragment -or $pageUri.AbsolutePath -ine $initialUri.AbsolutePath -or
            -not $visited.Add($pageUri.AbsoluteUri)) {
            throw 'Microsoft Graph returned an invalid collection continuation.'
        }
        # Validate the raw payload before PowerShell projects it into an object.
        $json = Invoke-MgGraphRequest -Method GET -Uri $pageUri.AbsoluteUri -ContentType 'application/json' -OutputType Json -ErrorAction Stop
        if ($json -isnot [string] -or [string]::IsNullOrWhiteSpace($json)) {
            throw 'Microsoft Graph returned invalid collection JSON.'
        }
        try {
            $document = [System.Text.Json.JsonDocument]::Parse($json, $jsonOptions)
            try {
                if ($document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) {
                    throw 'Expected a JSON object.'
                }
                $page = ConvertFrom-Json -InputObject $json -Depth $jsonOptions.MaxDepth -ErrorAction Stop
            }
            finally {
                $document.Dispose()
            }
        }
        catch {
            throw 'Microsoft Graph returned invalid collection JSON.'
        }
        if ($null -ne $page.PSObject.Properties['error']) {
            throw 'Microsoft Graph returned a collection error response.'
        }
        $continuation = $page.PSObject.Properties['@odata.nextLink']
        $nextLink = $null
        if ($null -ne $continuation) {
            $nextLink = $continuation.Value
            if ($null -eq $nextLink) {
                throw 'Microsoft Graph returned an invalid collection continuation.'
            }
        }
        foreach ($item in @(Get-EmergencyAccessGraphRows $page 'value' -IdentityProperties $IdentityProperties)) {
            $items.Add($item)
        }
    }
    return @($items)
}

function Confirm-EmergencyGroupAdoption {
    param(
        [Parameter(Mandatory)][object] $Group,
        [Parameter(Mandatory)][object[]] $Users,
        [switch] $RequireSelectedMembers,
        [switch] $IncludeMissingSelectedMembers
    )

    $members = @(Get-GraphCollection "groups/$($Group.id)/members?`$select=id,displayName,userPrincipalName")
    $selectedIds = @($Users | ForEach-Object { $_.id })
    $memberIds = @($members | ForEach-Object { $_.id })
    if ($RequireSelectedMembers) {
        $missingIds = @($selectedIds | Where-Object { $_ -notin $memberIds })
        if ($missingIds.Count -gt 0) {
            throw "Externally managed emergency group '$($Group.displayName)' does not contain selected emergency user object ID(s): $($missingIds -join ', '). No identity changes were made."
        }
    }

    $effectiveMembers = @($members)
    if ($IncludeMissingSelectedMembers) {
        foreach ($user in $Users | Where-Object { $_.id -notin $memberIds }) {
            $effectiveMembers += [pscustomobject]@{
                id = $user.id
                displayName = $user.displayName
                userPrincipalName = $user.userPrincipalName
            }
        }
    }

    $additionalMembers = @($effectiveMembers | Where-Object { $_.id -notin $selectedIds })
    Set-AzdValue AZD_EMERGENCY_GROUP_MEMBER_COUNT ([string]$effectiveMembers.Count)
    if ($additionalMembers.Count -eq 0) {
        if ($env:AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH) {
            Clear-AzdValue AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH
        }
        if ($env:AZD_ADOPTED_EMERGENCY_GROUP_ID) {
            Clear-AzdValue AZD_ADOPTED_EMERGENCY_GROUP_ID
        }
        return
    }

    $memberState = @($effectiveMembers.id | Sort-Object) -join ','
    $memberFingerprint = [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($memberState))
    ).ToLowerInvariant()
    Write-Warning "Emergency group '$($Group.displayName)' already contains $($additionalMembers.Count) additional member(s). Every current and future member of this group is excluded from every user-scoped Conditional Access policy. No members will be removed."
    foreach ($member in $additionalMembers) {
        $label = if ($member.userPrincipalName) { $member.userPrincipalName } elseif ($member.displayName) { $member.displayName } else { $member.id }
        Write-Warning "  Additional member: $label [$($member.id)]"
    }
    Write-Warning "Exact adoption fingerprint: $memberFingerprint"

    if ($env:AZD_ADOPTED_EMERGENCY_GROUP_ID -eq $Group.id -and
        $env:AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH -eq $memberFingerprint) {
        return
    }
    if (-not (Test-Interactive)) {
        throw "Explicit adoption is required before this group can become a Conditional Access exclusion. Review its members, then set AZD_ADOPTED_EMERGENCY_GROUP_ID to '$($Group.id)' and AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH to the exact fingerprint printed by an interactive run."
    }
    $confirmation = Read-Host "Type adopt to retain every current member and use this group as the emergency Conditional Access exclusion"
    if ($confirmation.Trim() -ne 'adopt') {
        throw 'The existing emergency group was not adopted. No members were removed and Conditional Access reconciliation was not started.'
    }
    Set-AzdValue AZD_ADOPTED_EMERGENCY_GROUP_ID $Group.id
    Set-AzdValue AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH $memberFingerprint
}

function Resolve-ExternallyManagedEmergencyObjects {
    $users = @(
        Invoke-Graph GET "users/$($env:AZD_EMERGENCY_USER1_ID)?`$select=id,userPrincipalName,displayName,accountEnabled,userType,onPremisesSyncEnabled"
        Invoke-Graph GET "users/$($env:AZD_EMERGENCY_USER2_ID)?`$select=id,userPrincipalName,displayName,accountEnabled,userType,onPremisesSyncEnabled"
    )
    $users = @($users | ForEach-Object { Assert-EmergencyUserSuitable -User $_ })
    Assert-DistinctEmergencyUsers -Users $users

    $group = Invoke-Graph GET "groups/$($env:AZD_EMERGENCY_GROUP_ID)?`$select=id,displayName,securityEnabled,groupTypes"
    if ($group.securityEnabled -ne $true -or 'DynamicMembership' -in @($group.groupTypes)) {
        throw "Externally managed emergency group '$($group.displayName)' must be a static security group."
    }
    Confirm-EmergencyGroupAdoption -Group $group -Users $users -RequireSelectedMembers
    return [pscustomobject]@{ Users = $users; Group = $group }
}

function Resolve-EmergencyGroup {
    param([object[]] $Users)

    if ($env:AZD_EMERGENCY_GROUP_ID) {
        Assert-OwnedObjectNotReplaced AZD_OWNED_EMERGENCY_GROUP_ID $env:AZD_EMERGENCY_GROUP_ID
        $group = Invoke-Graph GET "groups/$($env:AZD_EMERGENCY_GROUP_ID)?`$select=id,displayName,securityEnabled,groupTypes"
        if ($group.securityEnabled -ne $true -or 'DynamicMembership' -in @($group.groupTypes)) {
            throw "Existing emergency group '$($group.displayName)' must be a static security group."
        }
        return $group
    }

    $group = Invoke-Graph POST 'groups' @{
        displayName = 'Emergency Access Accounts'
        description = 'Cloud-only emergency access accounts excluded from Conditional Access.'
        mailEnabled = $false
        mailNickname = 'emergency-access-accounts'
        securityEnabled = $true
        groupTypes = @()
    }
    Set-AzdValue AZD_EMERGENCY_GROUP_ID $group.id
    Set-AzdValue AZD_OWNED_EMERGENCY_GROUP_ID $group.id
    return $group
}

function Add-DirectoryObjectMember {
    param(
        [Parameter(Mandatory)]
        [string] $CollectionPath,
        [Parameter(Mandatory)]
        [string] $ObjectId
    )

    try {
        Invoke-Graph GET "$CollectionPath/$ObjectId" | Out-Null
        return
    }
    catch {
        if ($_.Exception.Message -notmatch 'HTTP 404') {
            throw
        }
    }

    Invoke-Graph POST "$CollectionPath/`$ref" @{
        '@odata.id' = "$graphRoot/v1.0/directoryObjects/$ObjectId"
    } | Out-Null
}

function Resolve-AdministrativeUnit {
    if ($env:AZD_USE_RESTRICTED_AU -ne 'true') {
        return $null
    }
    if ($env:AZD_ADMINISTRATIVE_UNIT_ID) {
        Assert-OwnedObjectNotReplaced AZD_OWNED_ADMINISTRATIVE_UNIT_ID $env:AZD_ADMINISTRATIVE_UNIT_ID
        $unit = Invoke-Graph GET "directory/administrativeUnits/$($env:AZD_ADMINISTRATIVE_UNIT_ID)"
        if ($unit.isMemberManagementRestricted -ne $true) {
            throw "Existing administrative unit '$($unit.displayName)' is not a restricted management administrative unit."
        }
        return $unit
    }

    $unit = Invoke-Graph POST 'directory/administrativeUnits' @{
        displayName = 'Emergency Access'
        description = 'Restricted management administrative unit for emergency access objects.'
        isMemberManagementRestricted = $true
    }
    Set-AzdValue AZD_ADMINISTRATIVE_UNIT_ID $unit.id
    Set-AzdValue AZD_OWNED_ADMINISTRATIVE_UNIT_ID $unit.id
    return $unit
}

function Ensure-DirectoryRoleAssignment {
    param(
        [Parameter(Mandatory)][string] $UserId,
        [Parameter(Mandatory)][string] $RoleDefinitionId,
        [Parameter(Mandatory)][string] $RoleName
    )

    $filter = [Uri]::EscapeDataString("principalId eq '$UserId' and roleDefinitionId eq '$roleDefinitionId' and directoryScopeId eq '/'")
    $existing = Invoke-Graph GET "roleManagement/directory/roleAssignments?`$filter=$filter"
    if (@($existing.value).Count -eq 0) {
        Invoke-Graph POST 'roleManagement/directory/roleAssignments' @{
            principalId = $UserId
            roleDefinitionId = $RoleDefinitionId
            directoryScopeId = '/'
        } | Out-Null
        Write-Host "Assigned $RoleName to user $UserId."
    }
}

function Revoke-EmergencyUserSessions {
    param([Parameter(Mandatory)][object[]] $Users)

    foreach ($user in $Users) {
        $result = Invoke-Graph POST "users/$($user.id)/revokeSignInSessions"
        if ($result.value -ne $true) {
            throw "Microsoft Graph did not confirm session revocation for $($user.userPrincipalName)."
        }
        Write-Host "Revoked existing sign-in sessions for $($user.userPrincipalName)."
    }
}

function Ensure-GraphAppRoles {
    param([Parameter(Mandatory)][string] $PrincipalId)

    $principals = @(Get-GraphCollection "servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'&`$select=id,appRoles")
    if ($principals.Count -ne 1) {
        throw 'Microsoft Graph service principal was not resolved exactly once in this tenant.'
    }
    $graph = $principals[0]
    $appRoles = @(Get-EmergencyAccessGraphRows $graph 'appRoles')
    $existing = @(Get-GraphCollection "servicePrincipals/$PrincipalId/appRoleAssignments" -IdentityProperties @('appRoleId', 'resourceId'))
    $assignedIds = @($existing | Where-Object { $_.resourceId -eq $graph.id } | ForEach-Object { $_.appRoleId })
    # Application.Read.All is required by a current Conditional Access PATCH permissions issue.
    $requiredRoles = foreach ($permission in 'Policy.Read.All', 'Policy.ReadWrite.ConditionalAccess', 'Application.Read.All') {
        $matches = @($appRoles | Where-Object {
            $_.value -eq $permission -and 'Application' -in $_.allowedMemberTypes
        })
        if ($matches.Count -ne 1) {
            throw "Microsoft Graph application role '$permission' was not resolved exactly once."
        }
        $matches[0]
    }
    foreach ($role in $requiredRoles) {
        if ($role.id -notin $assignedIds) {
            Invoke-Graph POST "servicePrincipals/$PrincipalId/appRoleAssignments" @{
                principalId = $PrincipalId
                resourceId = $graph.id
                appRoleId = $role.id
            } | Out-Null
        }
    }
}

function Resolve-SentinelServicePrincipal {
    if ($env:AZD_DEPLOYMENT_MODE -ne 'sentinel-function' -and
        $env:AZD_ENABLE_SENTINEL_ACTIVITY_ALERTS -ne 'true') {
        return
    }

    $sentinelAppId = '98785600-1bb7-4fb9-b9fa-19afe2c8a360'
    $encodedFilter = [Uri]::EscapeDataString("appId eq '$sentinelAppId'")
    $principal = (Invoke-Graph GET "servicePrincipals?`$filter=$encodedFilter&`$select=id,appId,displayName").value |
        Select-Object -First 1
    if (-not $principal) {
        throw "The Azure Security Insights service principal '$sentinelAppId' was not found in this tenant."
    }
    Set-AzdValue AZD_SENTINEL_SERVICE_PRINCIPAL_ID $principal.id
}

function Ensure-FunctionAuthApplication {
    if ($env:AZD_DEPLOYMENT_MODE -ne 'sentinel-function') {
        return
    }

    $ownershipNames = @(
        'AZD_OWNED_FUNCTION_AUTH_APPLICATION_OBJECT_ID',
        'AZD_OWNED_FUNCTION_AUTH_SERVICE_PRINCIPAL_ID',
        'AZD_OWNED_FUNCTION_AUTH_CLIENT_ID',
        'AZD_OWNED_FUNCTION_AUTH_AUDIENCE',
        'AZD_OWNED_FUNCTION_AUTH_APP_ROLE_ID'
    )
    if ($env:AZD_FUNCTION_AUTH_CLIENT_ID -and
        $env:AZD_OWNED_FUNCTION_AUTH_CLIENT_ID -and
        $env:AZD_OWNED_FUNCTION_AUTH_CLIENT_ID -ne $env:AZD_FUNCTION_AUTH_CLIENT_ID) {
        throw "This environment owns Function authentication app '$($env:AZD_OWNED_FUNCTION_AUTH_CLIENT_ID)' but configuration selects '$($env:AZD_FUNCTION_AUTH_CLIENT_ID)'. Run 'azd down' before replacing the exact-owned API application, or use a new azd environment."
    }

    $application = $null
    $isOwned = $false
    if ($env:AZD_OWNED_FUNCTION_AUTH_APPLICATION_OBJECT_ID) {
        try {
            $application = Invoke-Graph GET "applications/$($env:AZD_OWNED_FUNCTION_AUTH_APPLICATION_OBJECT_ID)"
            $isOwned = $true
        }
        catch {
            if ($_.Exception.Message -notmatch 'HTTP 404') {
                throw
            }
            foreach ($name in $ownershipNames) {
                Clear-AzdValue $name
            }
        }
    }

    if (-not $application -and $env:AZD_FUNCTION_AUTH_CLIENT_ID) {
        $encodedFilter = [Uri]::EscapeDataString("appId eq '$($env:AZD_FUNCTION_AUTH_CLIENT_ID)'")
        $application = (Invoke-Graph GET "applications?`$filter=$encodedFilter").value |
            Select-Object -First 1
        if (-not $application) {
            throw "Function authentication application '$($env:AZD_FUNCTION_AUTH_CLIENT_ID)' was not found."
        }
    }

    if (-not $application) {
        $displayName = "azd-emergency-access-$($env:AZURE_ENV_NAME)"
        $application = Invoke-Graph POST 'applications' @{
            displayName = $displayName
            signInAudience = 'AzureADMyOrg'
        }
        $isOwned = $true
        Set-AzdValue AZD_OWNED_FUNCTION_AUTH_APPLICATION_OBJECT_ID $application.id
        Set-AzdValue AZD_OWNED_FUNCTION_AUTH_CLIENT_ID $application.appId
    }

    $audience = if ($env:AZD_FUNCTION_AUTH_AUDIENCE) {
        $env:AZD_FUNCTION_AUTH_AUDIENCE
    }
    else {
        "api://$($application.appId)"
    }
    $appRoles = @($application.appRoles)
    $invocationRole = $appRoles |
        Where-Object { $_.value -eq 'EmergencyAccess.Remediate' } |
        Select-Object -First 1
    if (-not $invocationRole) {
        $invocationRole = @{
            allowedMemberTypes = @('Application')
            description = 'Invoke targeted emergency access Conditional Access remediation.'
            displayName = 'Invoke emergency access remediation'
            id = [guid]::NewGuid().ToString()
            isEnabled = $true
            value = 'EmergencyAccess.Remediate'
        }
        $appRoles = @($appRoles + $invocationRole)
    }

    Invoke-Graph PATCH "applications/$($application.id)" @{
        identifierUris = @(@($application.identifierUris) + $audience | Select-Object -Unique)
        appRoles = $appRoles
        api = @{
            requestedAccessTokenVersion = 2
        }
    } | Out-Null
    Set-AzdValue AZD_FUNCTION_AUTH_CLIENT_ID $application.appId
    Set-AzdValue AZD_FUNCTION_AUTH_AUDIENCE $audience
    if ($isOwned) {
        Set-AzdValue AZD_OWNED_FUNCTION_AUTH_APPLICATION_OBJECT_ID $application.id
        Set-AzdValue AZD_OWNED_FUNCTION_AUTH_CLIENT_ID $application.appId
        Set-AzdValue AZD_OWNED_FUNCTION_AUTH_AUDIENCE $audience
        Set-AzdValue AZD_OWNED_FUNCTION_AUTH_APP_ROLE_ID ([string]$invocationRole.id)
    }

    $encodedSpFilter = [Uri]::EscapeDataString("appId eq '$($application.appId)'")
    $servicePrincipal = $null
    for ($attempt = 1; $attempt -le 6 -and -not $servicePrincipal; $attempt++) {
        $servicePrincipal = (Invoke-Graph GET "servicePrincipals?`$filter=$encodedSpFilter").value |
            Select-Object -First 1
        if (-not $servicePrincipal) {
            try {
                $servicePrincipal = Invoke-Graph POST 'servicePrincipals' @{ appId = $application.appId }
            }
            catch {
                $servicePrincipal = (Invoke-Graph GET "servicePrincipals?`$filter=$encodedSpFilter").value |
                    Select-Object -First 1
                if (-not $servicePrincipal -and $attempt -eq 6) {
                    throw
                }
            }
        }
        if (-not $servicePrincipal) {
            Start-Sleep -Seconds (2 * $attempt)
        }
    }
    if ($isOwned) {
        Set-AzdValue AZD_OWNED_FUNCTION_AUTH_SERVICE_PRINCIPAL_ID $servicePrincipal.id
    }
}

function Ensure-FunctionApiRoleAssignment {
    param([Parameter(Mandatory)][string] $PrincipalId)

    if ($env:AZD_DEPLOYMENT_MODE -ne 'sentinel-function') {
        return
    }

    $encodedFilter = [Uri]::EscapeDataString("appId eq '$($env:AZD_FUNCTION_AUTH_CLIENT_ID)'")
    $principals = @(Get-GraphCollection "servicePrincipals?`$filter=$encodedFilter&`$select=id,appRoles")
    if ($principals.Count -ne 1) {
        throw 'The Function authentication service principal was not resolved exactly once.'
    }
    $apiPrincipal = $principals[0]
    $roles = @(Get-EmergencyAccessGraphRows $apiPrincipal 'appRoles' |
        Where-Object { $_.value -eq 'EmergencyAccess.Remediate' -and 'Application' -in $_.allowedMemberTypes })
    if ($roles.Count -ne 1) {
        throw "The Function API application role 'EmergencyAccess.Remediate' was not resolved exactly once."
    }
    $role = $roles[0]

    $existing = @(Get-GraphCollection "servicePrincipals/$PrincipalId/appRoleAssignments" -IdentityProperties @('appRoleId', 'resourceId'))
    $assignedIds = @($existing | Where-Object { $_.resourceId -eq $apiPrincipal.id } | ForEach-Object { $_.appRoleId })
    if ($role.id -notin $assignedIds) {
        Invoke-Graph POST "servicePrincipals/$PrincipalId/appRoleAssignments" @{
            principalId = $PrincipalId
            resourceId = $apiPrincipal.id
            appRoleId = $role.id
        } | Out-Null
    }
}

function Test-PasskeyRestrictionAllowsKey {
    param(
        [Parameter(Mandatory)][object] $Key,
        [object] $Restrictions
    )

    if (-not $Restrictions -or $Restrictions.isEnforced -ne $true) {
        return $true
    }
    $aaGuid = ([string]$Key.aaGuid).Trim('{}').ToLowerInvariant()
    if (-not $aaGuid) {
        return $false
    }
    $configuredAaGuids = @(
        $Restrictions.aaGuids |
            ForEach-Object { ([string]$_).Trim('{}').ToLowerInvariant() }
    )
    if ($Restrictions.enforcementType -eq 'allow') {
        return $aaGuid -in $configuredAaGuids
    }
    if ($Restrictions.enforcementType -eq 'block') {
        return $aaGuid -notin $configuredAaGuids
    }
    return $false
}

function Assert-PasskeyPolicyApplicable {
    param(
        [Parameter(Mandatory)][string] $GroupId,
        [Parameter(Mandatory)][object[]] $Users
    )

    $policy = Invoke-Graph GET 'policies/authenticationMethodsPolicy/authenticationMethodConfigurations/Fido2'
    $state = Get-EmergencyAccessGraphField $policy 'state'
    if ($state -isnot [string] -or $state -notin @('enabled', 'disabled')) {
        throw 'Microsoft Graph did not return a valid passkey policy state.'
    }
    if ($state -ne 'enabled') {
        throw 'The tenant passkey (FIDO2) authentication method policy is disabled. Enable it before privileged roles are assigned.'
    }
    $includeTargets = @(Get-EmergencyAccessGraphRows $policy 'includeTargets' -UniqueId)
    $target = @($includeTargets | Where-Object id -eq $GroupId | Select-Object -First 1)
    if ($target.Count -eq 0) {
        $target = @($includeTargets | Where-Object id -eq 'all_users' | Select-Object -First 1)
    }
    if ($target.Count -eq 0) {
        throw "The passkey (FIDO2) policy does not directly target all users or emergency group '$GroupId'. Target the emergency group explicitly before privileged roles are assigned."
    }

    $excludeIds = @(Get-EmergencyAccessGraphRows $policy 'excludeTargets' -UniqueId | ForEach-Object { $_.id })
    if ('all_users' -in $excludeIds -or $GroupId -in $excludeIds) {
        throw "The passkey (FIDO2) policy excludes all users or emergency group '$GroupId'. Remove that exclusion before privileged roles are assigned."
    }
    foreach ($user in $Users) {
        if ($user.id -in $excludeIds) {
            throw "The passkey (FIDO2) policy directly excludes emergency account '$($user.userPrincipalName)'."
        }
        if ($excludeIds.Count -eq 0) {
            continue
        }
        $membershipIds = @(
            Get-GraphCollection "users/$($user.id)/transitiveMemberOf/microsoft.graph.group?`$select=id" |
                ForEach-Object { [string]$_.id }
        )
        $matchingExclusions = @($excludeIds | Where-Object { $_ -in $membershipIds })
        if ($matchingExclusions.Count -gt 0) {
            throw "The passkey (FIDO2) policy excludes emergency account '$($user.userPrincipalName)' through group(s): $($matchingExclusions -join ', '). Remove the exclusion before privileged roles are assigned."
        }
    }

    return [pscustomobject]@{
        Policy = $policy
        Target = $target[0]
    }
}

function Invoke-TapOnboarding {
    param([object[]] $Users, [string] $GroupId)

    $enableTap = $env:AZD_ENABLE_TAP_POLICY -eq 'true'
    if (-not $enableTap) {
        return
    }
    Assert-PasskeyPolicyApplicable -GroupId $GroupId -Users $Users | Out-Null
    if (-not (Test-Interactive)) {
        throw 'TAP onboarding requires an interactive terminal because each pass is shown once. Rerun interactively, or disable TAP only after preparing phishing-resistant authentication separately.'
    }

    $createdTaps = [Collections.Generic.List[object]]::new()
    try {
        $currentTap = Invoke-Graph GET 'policies/authenticationMethodsPolicy/authenticationMethodConfigurations/TemporaryAccessPass'
        $oneTime = Get-EmergencyAccessGraphField $currentTap 'isUsableOnce'
        if ($oneTime -isnot [bool]) {
            throw 'Microsoft Graph did not return a valid Temporary Access Pass reuse setting.'
        }
        if ($oneTime) {
            throw 'The tenant TAP policy permits only one-time passes. Reusable onboarding was requested, so an Authentication Policy Administrator must explicitly allow multi-use TAPs before rerunning.'
        }
        $minimumLifetime = Get-EmergencyAccessGraphField $currentTap 'minimumLifetimeInMinutes'
        $maximumLifetime = Get-EmergencyAccessGraphField $currentTap 'maximumLifetimeInMinutes'
        $state = Get-EmergencyAccessGraphField $currentTap 'state'
        if (($minimumLifetime -isnot [int] -and $minimumLifetime -isnot [long]) -or
            ($maximumLifetime -isnot [int] -and $maximumLifetime -isnot [long]) -or
            $state -isnot [string] -or $state -notin @('enabled', 'disabled')) {
            throw 'Microsoft Graph did not return valid Temporary Access Pass policy settings.'
        }
        if ($minimumLifetime -gt 60 -or $maximumLifetime -lt 60) {
            throw "The tenant TAP policy does not permit a 60-minute lifetime (minimum $minimumLifetime, maximum $maximumLifetime). Adjust the policy deliberately, then rerun."
        }

        $includeTargets = @(Get-EmergencyAccessGraphRows $currentTap 'includeTargets' -UniqueId)
        $targetIds = @($includeTargets | ForEach-Object { $_.id })
        $body = @{ '@odata.type' = '#microsoft.graph.temporaryAccessPassAuthenticationMethodConfiguration' }
        if ($GroupId -notin $targetIds) {
            $body.includeTargets = @($includeTargets + [pscustomobject]@{
                targetType = 'group'
                id = $GroupId
                isRegistrationRequired = $false
            })
            $targetIds += $GroupId
        }
        if ($state -ne 'enabled') { $body.state = 'enabled' }
        if ($body.Count -gt 1) {
            Invoke-Graph PATCH 'policies/authenticationMethodsPolicy/authenticationMethodConfigurations/TemporaryAccessPass' $body | Out-Null
            $verifiedTap = Invoke-Graph GET 'policies/authenticationMethodsPolicy/authenticationMethodConfigurations/TemporaryAccessPass'
            $verifiedIds = @(Get-EmergencyAccessGraphRows $verifiedTap 'includeTargets' -UniqueId | ForEach-Object { $_.id })
            $verifiedState = Get-EmergencyAccessGraphField $verifiedTap 'state'
            if ($verifiedState -isnot [string] -or $verifiedState -ne 'enabled' -or
                @($targetIds | Where-Object { $_ -notin $verifiedIds }).Count -gt 0) {
                throw 'The Temporary Access Pass policy did not retain the enabled emergency-group target and existing targets after PATCH.'
            }
        }

        try {
            foreach ($user in $Users) {
                $tap = Invoke-Graph POST "users/$($user.id)/authentication/temporaryAccessPassMethods" @{
                    lifetimeInMinutes = 60
                    isUsableOnce = $false
                }
                $createdTaps.Add([pscustomobject]@{
                    UserId = $user.id
                    UserPrincipalName = $user.userPrincipalName
                    MethodId = $tap.id
                })
                Write-Host "Temporary Access Pass for $($user.userPrincipalName) (shown once): $($tap.temporaryAccessPass)"
            }
            Write-Host ''
            Write-Host 'Register two physical FIDO2 security keys for every emergency account now.'
            Write-Host 'Open https://mysignins.microsoft.com/security-info in a private browser session for each account.'
            Read-Host 'After passkey registration is complete for every account, press Enter to verify' | Out-Null
            $keyFingerprint = Assert-EmergencySecurityKeys -Users $Users -GroupId $GroupId
        }
        finally {
            $cleanupErrors = [Collections.Generic.List[string]]::new()
            foreach ($createdTap in $createdTaps) {
                try {
                    Invoke-Graph DELETE "users/$($createdTap.UserId)/authentication/temporaryAccessPassMethods/$($createdTap.MethodId)"
                    Write-Host "Removed the onboarding TAP for $($createdTap.UserPrincipalName)."
                }
                catch {
                    $cleanupErrors.Add("$($createdTap.UserPrincipalName): $($_.Exception.Message)")
                }
            }
            if ($cleanupErrors.Count -gt 0) {
                throw "One or more onboarding TAPs could not be removed: $($cleanupErrors -join '; ')"
            }
        }
        return $keyFingerprint
    }
    catch {
        throw "TAP and passkey onboarding did not complete, so privileged roles were not assigned. $($_.Exception.Message)"
    }
}

function Get-EmergencySecurityKeyInventory {
    param([Parameter(Mandatory)][string] $UserId)

    $methods = @(Get-GraphCollection "users/$UserId/authentication/fido2Methods")
    $methodIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($method in $methods) {
        if (-not $methodIds.Add($method.id)) {
            throw 'Microsoft Graph returned a duplicate FIDO2 authentication method for an emergency account.'
        }
    }
    return $methods
}

function Assert-EmergencySecurityKeys {
    param(
        [Parameter(Mandatory)][object[]] $Users,
        [Parameter(Mandatory)][string] $GroupId
    )

    $applicability = Assert-PasskeyPolicyApplicable -GroupId $GroupId -Users $Users
    $policy = $applicability.Policy
    $profileIds = @($applicability.Target.allowedPasskeyProfiles | Where-Object { $_ })
    if ($profileIds.Count -eq 0 -and $policy.defaultPasskeyProfile) {
        $profileIds = @([string]$policy.defaultPasskeyProfile)
    }
    $availableProfiles = @($policy.passkeyProfiles | Where-Object { $_ })
    $profiles = @($availableProfiles | Where-Object { $_.id -in $profileIds })
    if ($availableProfiles.Count -gt 0 -and $profileIds.Count -eq 0) {
        throw 'The applicable passkey-policy target does not expose an allowed passkey profile. Assign an explicit device-bound profile before privileged roles are assigned.'
    }
    if ($profileIds.Count -gt 0 -and $profiles.Count -ne @($profileIds | Select-Object -Unique).Count) {
        throw 'The applicable passkey-policy target references a profile that was not returned by Microsoft Graph. Resolve the policy inconsistency before privileged roles are assigned.'
    }
    $fingerprintEntries = [Collections.Generic.List[string]]::new()

    foreach ($user in $Users) {
        $methods = @(Get-EmergencySecurityKeyInventory -UserId $user.id)
        $securityKeys = @($methods | Where-Object { $_.passkeyType -eq 'deviceBound' })
        $allowedKeys = if ($profiles.Count -gt 0) {
            @($securityKeys | Where-Object {
                $key = $_
                @($profiles | Where-Object {
                    ([string]$_.passkeyTypes) -match '(^|,)\s*deviceBound\s*(,|$)' -and
                        (Test-PasskeyRestrictionAllowsKey -Key $key -Restrictions $_.keyRestrictions)
                }).Count -gt 0
            })
        }
        else {
            @($securityKeys | Where-Object {
                Test-PasskeyRestrictionAllowsKey -Key $_ -Restrictions $policy.keyRestrictions
            })
        }
        if ($allowedKeys.Count -lt 2) {
            throw "Emergency account '$($user.userPrincipalName)' has $($allowedKeys.Count) device-bound FIDO2 security key(s) allowed by its effective passkey profile. Register and test at least two permitted physical security keys before privileged roles are assigned."
        }
        foreach ($key in $allowedKeys) {
            $fingerprintEntries.Add("$($user.id):$($key.id)")
        }
        Write-Host "Verified $($allowedKeys.Count) permitted device-bound FIDO2 security keys for $($user.userPrincipalName)."
    }
    $fingerprintState = @($fingerprintEntries | Sort-Object) -join ','
    return [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($fingerprintState))
    ).ToLowerInvariant()
}

function Invoke-EmergencySecurityKeyDrill {
    param([Parameter(Mandatory)][object[]] $Users)

    if (-not (Test-Interactive)) {
        Write-Warning 'The deployment verified registered device-bound FIDO2 methods but could not perform the required operator sign-in drill in a noninteractive terminal. Complete and document a sign-in with each physical key before treating the deployment as operational.'
        return $false
    }

    Write-Host ''
    Write-Warning 'TAP sessions have been revoked. Test every physical security key now; registration records alone do not prove that a key can sign in.'
    foreach ($user in $Users) {
        Write-Host "  Sign in as $($user.userPrincipalName) once with each of its two separately stored security keys."
    }
    $confirmation = Read-Host 'Type tested only after every listed security key completed a fresh sign-in'
    if ($confirmation.Trim() -ne 'tested') {
        throw 'The security-key sign-in drill was not confirmed, so privileged roles were not assigned.'
    }
    return $true
}

$allowInteractiveGraph = Test-Interactive
Connect-EmergencyAccessBootstrapGraph `
    -AllowInteractive:$allowInteractiveGraph `
    -AllowContextReplacement:$allowInteractiveGraph | Out-Null
if ($Phase -in 'All', 'Identities') {
    if ($env:AZD_MANAGE_EMERGENCY_IDENTITIES -eq 'true') {
        $users = @(
            Resolve-EmergencyUser 1
            Resolve-EmergencyUser 2
        )
        if ($env:AZD_ENABLE_LIMITED_EMERGENCY_ACCOUNT -eq 'true') {
            $users += Resolve-EmergencyUser 3
        }
        $users = @($users | ForEach-Object { Assert-EmergencyUserSuitable -User $_ })
        Assert-DistinctEmergencyUsers -Users $users
        $group = Resolve-EmergencyGroup -Users $users
        Confirm-EmergencyGroupAdoption `
            -Group $group `
            -Users $users `
            -IncludeMissingSelectedMembers
        foreach ($user in $users) {
            Add-DirectoryObjectMember "groups/$($group.id)/members" $user.id
        }
        Confirm-EmergencyGroupAdoption -Group $group -Users $users -RequireSelectedMembers

        $administrativeUnit = Resolve-AdministrativeUnit
        if ($administrativeUnit) {
            foreach ($object in @($users) + @($group)) {
                Add-DirectoryObjectMember "directory/administrativeUnits/$($administrativeUnit.id)/members" $object.id
            }
        }
    }
    else {
        Resolve-ExternallyManagedEmergencyObjects | Out-Null
    }
    Resolve-SentinelServicePrincipal
    Ensure-FunctionAuthApplication
}

if ($Phase -in 'All', 'Workload') {
    if ($env:AZD_MANAGE_EMERGENCY_IDENTITIES -eq 'true') {
        $users = @(
            Invoke-Graph GET "users/$($env:AZD_EMERGENCY_USER1_ID)?`$select=id,userPrincipalName,displayName,accountEnabled,userType,onPremisesSyncEnabled"
            Invoke-Graph GET "users/$($env:AZD_EMERGENCY_USER2_ID)?`$select=id,userPrincipalName,displayName,accountEnabled,userType,onPremisesSyncEnabled"
        )
        if ($env:AZD_ENABLE_LIMITED_EMERGENCY_ACCOUNT -eq 'true') {
            $users += Invoke-Graph GET "users/$($env:AZD_EMERGENCY_USER3_ID)?`$select=id,userPrincipalName,displayName,accountEnabled,userType,onPremisesSyncEnabled"
        }
        $users = @($users | ForEach-Object { Assert-EmergencyUserSuitable -User $_ })
        Assert-DistinctEmergencyUsers -Users $users
        # Validate the inventory before any workload reconciliation. An empty inventory
        # can be valid before TAP enrollment. The post-enrollment gate reads it again.
        foreach ($user in $users) {
            Get-EmergencySecurityKeyInventory -UserId $user.id | Out-Null
        }
        $group = Resolve-EmergencyGroup -Users $users
        Confirm-EmergencyGroupAdoption -Group $group -Users $users -RequireSelectedMembers
    }
    else {
        $externalObjects = Resolve-ExternallyManagedEmergencyObjects
        $users = @($externalObjects.Users)
    }

    $principalIds = @($env:AZURE_WORKLOAD_PRINCIPAL_IDS -split ',') | Where-Object { $_ }
    if ($principalIds.Count -eq 0) {
        throw 'Infrastructure did not output AZURE_WORKLOAD_PRINCIPAL_IDS.'
    }
    if ($env:AZD_DEPLOYMENT_MODE -eq 'sentinel-function' -and
        -not $env:AZURE_PLAYBOOK_PRINCIPAL_ID) {
        throw 'Infrastructure did not output AZURE_PLAYBOOK_PRINCIPAL_ID.'
    }

    $remediation = Invoke-EmergencyAccessRemediation `
        -EmergencyAccountsGroupObjectId $env:AZD_EMERGENCY_GROUP_ID `
        -SkipManagedIdentityConnection
    Write-Host "Conditional Access reconciliation completed: $($remediation.policiesUpdated) updated, $($remediation.policiesAlreadyExcluded) already protected."

    if ($env:AZD_MANAGE_EMERGENCY_IDENTITIES -eq 'true') {
        $currentUserFingerprint = (@($users.id | Sort-Object) -join ',')
        $keyFingerprint = $null
        if ($env:AZD_ONBOARDED_EMERGENCY_USER_IDS -ne $currentUserFingerprint) {
            if ($env:AZD_ENABLE_TAP_POLICY -eq 'true') {
                $keyFingerprint = Invoke-TapOnboarding -Users $users -GroupId $env:AZD_EMERGENCY_GROUP_ID
            }
            else {
                $keyFingerprint = Assert-EmergencySecurityKeys -Users $users -GroupId $env:AZD_EMERGENCY_GROUP_ID
            }
            Revoke-EmergencyUserSessions -Users $users
            Set-AzdValue AZD_ONBOARDED_EMERGENCY_USER_IDS $currentUserFingerprint
        }
        else {
            $keyFingerprint = Assert-EmergencySecurityKeys -Users $users -GroupId $env:AZD_EMERGENCY_GROUP_ID
        }
        if ($env:AZD_SECURITY_KEY_DRILL_FINGERPRINT -ne $keyFingerprint) {
            if ($env:AZD_SECURITY_KEY_DRILL_FINGERPRINT) {
                Clear-AzdValue AZD_SECURITY_KEY_DRILL_FINGERPRINT
            }
            if (Invoke-EmergencySecurityKeyDrill -Users $users) {
                Revoke-EmergencyUserSessions -Users $users
                Set-AzdValue AZD_SECURITY_KEY_DRILL_FINGERPRINT $keyFingerprint
            }
        }

        foreach ($user in $users | Select-Object -First 2) {
            Ensure-DirectoryRoleAssignment -UserId $user.id `
                -RoleDefinitionId '62e90394-69f5-4237-9190-012177145e10' `
                -RoleName 'Global Administrator'
        }
        if ($env:AZD_ENABLE_LIMITED_EMERGENCY_ACCOUNT -eq 'true') {
            $limitedUser = $users[2]
            Ensure-DirectoryRoleAssignment -UserId $limitedUser.id `
                -RoleDefinitionId 'b1be1c3e-b65d-4f19-8427-f6fa0d97feb9' `
                -RoleName 'Conditional Access Administrator'
            Ensure-DirectoryRoleAssignment -UserId $limitedUser.id `
                -RoleDefinitionId '0526716b-113d-4c15-b2c8-68e3c22b9f80' `
                -RoleName 'Authentication Policy Administrator'
        }
    }

    foreach ($principalId in $principalIds) {
        Ensure-GraphAppRoles $principalId.Trim()
    }
    if ($env:AZD_DEPLOYMENT_MODE -eq 'sentinel-function') {
        Ensure-FunctionApiRoleAssignment $env:AZURE_PLAYBOOK_PRINCIPAL_ID
    }
}
Write-Host "Tenant bootstrap phase '$Phase' completed."
