Set-StrictMode -Version Latest

function Get-EmergencyAccessGraphField {
    param(
        [AllowNull()][object] $Response,
        [Parameter(Mandatory)][string] $Name
    )

    if ($Response -is [Collections.IDictionary]) {
        return ,$Response[$Name]
    }
    if ($null -ne $Response) {
        $property = $Response.PSObject.Properties[$Name]
        if ($property) { return ,$property.Value }
    }
}

function Get-EmergencyAccessGraphRows {
    param(
        [AllowNull()][object] $Response,
        [Parameter(Mandatory)][string] $Property,
        [string[]] $IdentityProperties = @('id'),
        [switch] $UniqueId
    )

    $rows = Get-EmergencyAccessGraphField -Response $Response -Name $Property
    if ($rows -isnot [Collections.IList]) {
        throw "Microsoft Graph response must contain an array in '$Property'."
    }
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $rows) {
        foreach ($name in $IdentityProperties) {
            $part = Get-EmergencyAccessGraphField -Response $row -Name $name
            if ($part -isnot [string] -or [string]::IsNullOrWhiteSpace($part)) {
                throw "Microsoft Graph '$Property' contains a row without a valid '$name'."
            }
        }
        if ($UniqueId -and -not $ids.Add($row.id)) {
            throw "Microsoft Graph '$Property' contains duplicate target IDs."
        }
        $row
    }
}

Export-ModuleMember -Function Get-EmergencyAccessGraphField, Get-EmergencyAccessGraphRows
