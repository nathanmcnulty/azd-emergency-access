function Test-CleanupGuid {
    param([string] $Id)

    $parsed = [guid]::Empty
    return $Id.Length -eq 36 -and [guid]::TryParseExact($Id, 'D', [ref]$parsed) -and $parsed -ne [guid]::Empty
}

function Test-OwnedObjectId {
    param(
        [string] $CurrentId,
        [string] $OwnedId
    )

    return (Test-CleanupGuid $OwnedId) -and $OwnedId.Equals($CurrentId, [StringComparison]::OrdinalIgnoreCase)
}

function Test-OwnedSentinelResourceId {
    param(
        [Parameter(Mandatory)][string] $ResourceId,
        [Parameter(Mandatory)][string] $SubscriptionId,
        [Parameter(Mandatory)][string] $ResourceGroup,
        [Parameter(Mandatory)][string] $WorkspaceName,
        [Parameter(Mandatory)]
        [ValidateSet('alertRules', 'automationRules')]
        [string] $ResourceType
    )

    $prefix = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.OperationalInsights/workspaces/$WorkspaceName/providers/Microsoft.SecurityInsights/$ResourceType/"
    if (-not $ResourceId.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    $leaf = $ResourceId.Substring($prefix.Length)
    return Test-CleanupGuid $leaf
}

function Test-OwnedWorkspaceRoleAssignmentId {
    param(
        [string] $ResourceId,
        [string] $SubscriptionId,
        [string] $ResourceGroup,
        [string] $WorkspaceName
    )

    $prefix = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.OperationalInsights/workspaces/$WorkspaceName/providers/Microsoft.Authorization/roleAssignments/"
    return $ResourceId.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and
        (Test-CleanupGuid $ResourceId.Substring($prefix.Length))
}

function Assert-CleanupGraphContext {
    param([Parameter(Mandatory)] $Session)

    $active = Get-MgContext -ErrorAction Stop
    if ($Session.tenantId -isnot [string] -or -not (Test-OwnedObjectId $env:AZURE_TENANT_ID $Session.tenantId) -or
        $Session.probeSucceeded -isnot [bool] -or -not $Session.probeSucceeded -or
        $Session.account -isnot [string] -or [string]::IsNullOrWhiteSpace($Session.account) -or
        $active.TenantId -isnot [string] -or -not (Test-OwnedObjectId $active.TenantId $Session.tenantId) -or
        $active.Account -isnot [string] -or $active.Account -ine $Session.account -or
        $active.Environment -isnot [string] -or $active.Environment -ine 'Global' -or
        ($active.AuthType -isnot [string] -and $active.AuthType -isnot [enum]) -or
        $active.AuthType.ToString() -ine 'Delegated') {
        throw 'Cleanup Graph context does not match the proven session. Ownership retained.'
    }
}

# Keep the HTTP request and the raw body together. A DELETE response, a message
# containing "404", or a missing parent/scope is not an object absence receipt.
function Read-CleanupResponse {
    param(
        [Parameter(Mandatory)] $Response,
        [Parameter(Mandatory)][string] $Uri,
        [Parameter(Mandatory)][int] $Status,
        [string] $Content
    )

    if ($Response -isnot [Net.Http.HttpResponseMessage] -or
        $Response.RequestMessage.Method.Method -cne 'GET' -or
        -not $Uri.Equals($Response.RequestMessage.RequestUri.AbsoluteUri, [StringComparison]::Ordinal) -or
        [int]$Response.StatusCode -ne $Status) {
        throw 'Unexpected cleanup readback request or status. Ownership retained.'
    }
    if (-not $PSBoundParameters.ContainsKey('Content')) {
        $Content = $Response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    }
    $options = [Text.Json.JsonDocumentOptions]::new()
    $options.AllowDuplicateProperties = $false
    $document = [Text.Json.JsonDocument]::Parse($Content, $options)
    try {
        $root = $document.RootElement
        $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($property in $root.EnumerateObject()) {
            if (-not $names.Add($property.Name)) { throw 'Ambiguous cleanup response.' }
        }
        if ($Status -eq 200) {
            if ($names.Contains('error')) { throw 'Subscription readback returned an error.' }
            return $root.Clone()
        }

        if ($names.Count -ne 1) { throw 'Ambiguous cleanup error envelope.' }
        $detail = $root.GetProperty('error')
        $names.Clear()
        foreach ($property in $detail.EnumerateObject()) {
            if (-not $names.Add($property.Name) -or
                $property.Name -cnotin 'code', 'message', 'target', 'innerError', 'innererror') {
                throw 'Ambiguous cleanup error.'
            }
            if ($property.Name -ieq 'innerError') {
                # Accept diagnostic metadata, never a second (possibly conflicting) error.
                foreach ($field in $property.Value.EnumerateObject()) {
                    if ($field.Name -cnotin 'date', 'request-id', 'client-request-id' -or
                        $field.Value.ValueKind -ne 'String') {
                        throw 'Ambiguous cleanup error metadata.'
                    }
                }
            }
        }
        if ([string]::IsNullOrWhiteSpace($detail.GetProperty('message').GetString())) {
            throw 'Missing cleanup error message.'
        }
        return $detail.Clone()
    }
    finally { $document.Dispose() }
}

function Assert-CleanupGraphAbsence {
    param(
        [Parameter(Mandatory)][string] $Uri,
        [Parameter(Mandatory)] $Session
    )

    Assert-CleanupGraphContext $Session
    $response = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType HttpResponseMessage `
        -SkipHttpErrorCheck -ErrorAction Stop
    try {
        Assert-CleanupGraphContext $Session
        $detail = Read-CleanupResponse -Response $response -Uri $Uri -Status 404
        $target = [Text.Json.JsonElement]::new()
        if (-not $detail.GetProperty('code').ValueEquals('Request_ResourceNotFound') -or
            ($detail.TryGetProperty('target', [ref]$target) -and
                -not (Test-OwnedObjectId $target.GetString() $Uri.Split('/')[-1]))) {
            throw 'Graph object absence was not confirmed. Ownership retained.'
        }
    }
    finally {
        if ($response -is [Net.Http.HttpResponseMessage]) { $response.Dispose() }
    }
}

Export-ModuleMember -Function Test-CleanupGuid, Test-OwnedObjectId, Test-OwnedSentinelResourceId, Test-OwnedWorkspaceRoleAssignmentId,
    Assert-CleanupGraphContext, Assert-CleanupGraphAbsence, Read-CleanupResponse
