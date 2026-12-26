function Assert-TenantMatch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $ExpectedTenantId,
        [Parameter(Mandatory)][string] $SubscriptionTenantId,
        [Parameter(Mandatory)][string] $ActiveTenantId
    )

    foreach ($id in @($ExpectedTenantId, $SubscriptionTenantId, $ActiveTenantId)) {
        $parsed = [guid]::Empty
        if (-not [guid]::TryParse($id, [ref]$parsed)) {
            throw 'Tenant context values must all be valid tenant GUIDs.'
        }
    }
    if ($ExpectedTenantId -ne $SubscriptionTenantId -or $ExpectedTenantId -ne $ActiveTenantId) {
        throw "Tenant context mismatch. The azd environment expects tenant '$ExpectedTenantId', the subscription belongs to '$SubscriptionTenantId', and Azure CLI is active in '$ActiveTenantId'. Select the correct tenant before any Microsoft Graph mutation."
    }
}

function Assert-SubscriptionOwnerTenant {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $ExpectedTenantId,
        [Parameter(Mandatory)][string] $SubscriptionTenantId
    )

    foreach ($id in @($ExpectedTenantId, $SubscriptionTenantId)) {
        $parsed = [guid]::Empty
        if (-not [guid]::TryParse($id, [ref]$parsed)) {
            throw 'Tenant context values must all be valid tenant GUIDs.'
        }
    }
    if ($ExpectedTenantId -ne $SubscriptionTenantId) {
        throw "Tenant context mismatch. The azd environment expects tenant '$ExpectedTenantId', but the selected subscription belongs to '$SubscriptionTenantId'. Refusing to select the subscription or change environment settings."
    }
}

function Assert-AzdTenantContext {
    [CmdletBinding()]
    param([switch] $PassThru)

    if (-not $env:AZURE_SUBSCRIPTION_ID -or -not $env:AZURE_TENANT_ID) {
        throw 'AZURE_SUBSCRIPTION_ID and AZURE_TENANT_ID are required before Microsoft Graph operations.'
    }
    $subscriptionJson = & az account show --subscription $env:AZURE_SUBSCRIPTION_ID `
        --query '{id:id,tenantId:tenantId}' --output json --only-show-errors
    if ($LASTEXITCODE -ne 0 -or -not $subscriptionJson) {
        throw "Unable to resolve the tenant for subscription '$($env:AZURE_SUBSCRIPTION_ID)'."
    }
    $subscription = $subscriptionJson | ConvertFrom-Json
    $activeJson = & az account show `
        --query '{id:id,tenantId:tenantId,environmentName:environmentName,user:user}' `
        --output json --only-show-errors
    if ($LASTEXITCODE -ne 0 -or -not $activeJson) {
        throw 'Unable to resolve the active Azure CLI tenant.'
    }
    $active = $activeJson | ConvertFrom-Json
    Assert-TenantMatch -ExpectedTenantId $env:AZURE_TENANT_ID `
        -SubscriptionTenantId ([string] $subscription.tenantId) -ActiveTenantId ([string] $active.tenantId)
    if ([string] $active.id -ne [string] $env:AZURE_SUBSCRIPTION_ID) {
        throw "Azure subscription mismatch. The azd environment expects '$($env:AZURE_SUBSCRIPTION_ID)' but Azure CLI is active in '$($active.id)'."
    }
    if ($PassThru) {
        return $active
    }
}

function Invoke-AzdEnvironmentValueRead {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name)

    if (-not (Get-Command azd -ErrorAction SilentlyContinue)) { return $null }
    $value = & azd env get-value $Name 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return ($value -join "`n").Trim()
}

function Get-AzdEnvironmentValue {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name)

    $processValue = [Environment]::GetEnvironmentVariable($Name)
    if ($null -ne $processValue -and $processValue -ne '') { return $processValue }
    $value = Invoke-AzdEnvironmentValueRead -Name $Name
    if ($value) {
        [Environment]::SetEnvironmentVariable($Name, $value, 'Process')
        return $value
    }
    return $null
}

function ConvertTo-EmergencyAccessGraphClientId {
    param([string] $Value)

    $clientId = [guid]::Empty
    if (-not [guid]::TryParse($Value, [ref] $clientId) -or $clientId -eq [guid]::Empty) {
        throw 'Set AZD_GRAPH_CLIENT_ID to the nonempty application (client) GUID of the Emergency Access delegated Graph app registration.'
    }
    if ($clientId -eq [guid]'14d82eec-204b-4c2f-b7e8-296a70dab67e') {
        throw 'AZD_GRAPH_CLIENT_ID must identify your Emergency Access app registration. The shared Microsoft Graph PowerShell SDK app ID is reserved.'
    }
    return $clientId
}

Export-ModuleMember -Function ConvertTo-EmergencyAccessGraphClientId, Assert-TenantMatch, Assert-SubscriptionOwnerTenant, Assert-AzdTenantContext, Get-AzdEnvironmentValue
