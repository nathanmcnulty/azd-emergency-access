function New-FunctionPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $SourcePath,
        [Parameter(Mandatory)]
        [ValidateSet('function-scheduled', 'sentinel-function')]
        [string] $Mode,
        [Parameter(Mandatory)][string] $DestinationPath
    )

    $triggerName = if ($Mode -eq 'function-scheduled') {
        'TimerRemediation'
    }
    else {
        'HttpRemediation'
    }

    $runtimeFiles = @(
        'host.json'
        'profile.ps1'
        'requirements.psd1'
        'shared/EmergencyAccess.Remediation.psm1'
        "$triggerName/function.json"
        "$triggerName/run.ps1"
    )
    foreach ($file in $runtimeFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $SourcePath $file) -PathType Leaf)) {
            throw "Missing required Function package file: $file"
        }
    }

    foreach ($file in $runtimeFiles) {
        $target = Join-Path $DestinationPath $file
        [void](New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force -ErrorAction Stop)
        Copy-Item -LiteralPath (Join-Path $SourcePath $file) -Destination $target -ErrorAction Stop
    }

    return $DestinationPath
}

Export-ModuleMember -Function New-FunctionPackage

