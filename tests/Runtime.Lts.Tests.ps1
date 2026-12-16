Describe 'Flex Function PowerShell LTS selection' {
    BeforeAll {
        $repoRoot = Join-Path $PSScriptRoot '..'
        $flex = Get-Content (Join-Path $repoRoot 'infra/modules/function-flex.bicep') -Raw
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

    It 'selects PowerShell 7.6 in the shared Flex module and both compiled consumers' {
        $flex | Should -Match "runtime:\s*\{\s*name: 'powershell'\s*version: '7\.6'"
        $apps = @($resources | Where-Object type -EQ 'Microsoft.Web/sites')
        $apps.Count | Should -Be 2
        foreach ($app in $apps) {
            $app.properties.functionAppConfig.runtime.name | Should -Be 'powershell'
            $app.properties.functionAppConfig.runtime.version | Should -Be '7.6'
        }
    }
}
