Describe 'Azure Automation PowerShell LTS selection' {
    BeforeAll {
        $repoRoot = Join-Path $PSScriptRoot '..'
        $automation = Get-Content (Join-Path $repoRoot 'infra/modes/automation-scheduled.bicep') -Raw
        $template = Get-Content (Join-Path $repoRoot 'infra/main.json') -Raw | ConvertFrom-Json -Depth 100
        function Get-TemplateResource {
            param($Template)
            foreach ($resource in @($Template.resources)) {
                $resource
                if ($resource.properties.template) { Get-TemplateResource $resource.properties.template }
            }
        }
        $resources = @(Get-TemplateResource $template)
    }

    It 'binds the compiled runbook to the new PowerShell 7.6 environment' {
        $automation | Should -Match "runtimeEnvironment: runtime\.name"
        $runtimes = @($resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runtimeEnvironments')
        $runtimes.Count | Should -Be 1
        $runtimes[0].name | Should -Match 'PowerShell-7-6'
        $runtimes[0].properties.runtime.language | Should -Be 'PowerShell'
        $runtimes[0].properties.runtime.version | Should -Be '7.6'
        $runbooks = @($resources | Where-Object type -EQ 'Microsoft.Automation/automationAccounts/runbooks')
        $runbooks.Count | Should -Be 1
        $runbooks[0].properties.runtimeEnvironment | Should -Be 'PowerShell-7-6'
        $runtimes[0].properties.defaultPackages.Az | Should -Be '15.1.0'
    }
}
