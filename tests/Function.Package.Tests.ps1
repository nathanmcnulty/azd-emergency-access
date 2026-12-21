BeforeAll {
    Import-Module "$PSScriptRoot\..\scripts\Function.Package.psm1" -Force
    $sourcePath = "$PSScriptRoot\..\src\functions"
}

Describe 'Mode-specific Function packaging' {
    It 'disables unsupported Flex managed dependencies' {
        $hostConfig = Get-Content -LiteralPath (Join-Path $sourcePath 'host.json') -Raw | ConvertFrom-Json
        $hostConfig.managedDependency.enabled | Should -BeFalse
        (Import-PowerShellDataFile (Join-Path $sourcePath 'requirements.psd1')).Count | Should -Be 0
    }

    It 'packages only the timer trigger for scheduled mode' {
        $destination = Join-Path $TestDrive 'scheduled'
        New-FunctionPackage -SourcePath $sourcePath -Mode function-scheduled `
            -DestinationPath $destination | Out-Null

        Test-Path (Join-Path $destination 'TimerRemediation\function.json') | Should -BeTrue
        Test-Path (Join-Path $destination 'HttpRemediation') | Should -BeFalse
        Test-Path (Join-Path $destination 'shared\EmergencyAccess.Remediation.psm1') | Should -BeTrue
    }

    It 'packages only the HTTP trigger for Sentinel mode' {
        $destination = Join-Path $TestDrive 'sentinel'
        New-FunctionPackage -SourcePath $sourcePath -Mode sentinel-function `
            -DestinationPath $destination | Out-Null

        Test-Path (Join-Path $destination 'HttpRemediation\function.json') | Should -BeTrue
        Test-Path (Join-Path $destination 'TimerRemediation') | Should -BeFalse
        Test-Path (Join-Path $destination 'shared\EmergencyAccess.Remediation.psm1') | Should -BeTrue
    }
}

Describe 'Function deployment staging' {
    BeforeAll {
        function az { throw 'The packaging tests must never invoke Azure CLI.' }
    }

    BeforeEach {
        $previousMode = $env:AZD_DEPLOYMENT_MODE
        $previousApp = $env:AZURE_FUNCTION_APP_NAME
        $env:AZD_DEPLOYMENT_MODE = 'sentinel-function'
        $env:AZURE_FUNCTION_APP_NAME = 'local-package-test'
    }

    AfterEach {
        $env:AZD_DEPLOYMENT_MODE = $previousMode
        $env:AZURE_FUNCTION_APP_NAME = $previousApp
    }

    It 'creates the Graph SDK destination before saving and removes staging on failure' {
        Mock Save-Module {
            Test-Path -LiteralPath $Path -PathType Container | Should -BeTrue
            Split-Path (Split-Path $Path -Parent) -Parent |
                Set-Content -LiteralPath (Join-Path $TestDrive 'staged-package-path.txt')
            throw 'Synthetic dependency failure'
        }

        { & "$PSScriptRoot/../scripts/Deploy-Function.ps1" } |
            Should -Throw '*Synthetic dependency failure*'
        Should -Invoke Save-Module -Exactly -Times 1 -ParameterFilter {
            $Name -eq 'Microsoft.Graph.Authentication' -and $RequiredVersion -eq '2.32.0'
        }
        $stagedPackageRoot = Get-Content -LiteralPath (Join-Path $TestDrive 'staged-package-path.txt')
        Test-Path -LiteralPath $stagedPackageRoot | Should -BeFalse
    }
}
