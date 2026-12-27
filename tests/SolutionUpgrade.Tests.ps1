#Requires -Version 7.6

Describe 'Standalone solution release maintenance' {
    BeforeAll {
        $root = Split-Path -Parent $PSScriptRoot
        $name = (Select-String -LiteralPath (Join-Path $root 'azure.yaml') -Pattern '^name: ([a-z0-9-]+)$').Matches[0].Groups[1].Value
        $upgrader = Join-Path $root 'scripts/Update-Solution.ps1'
        $generator = Join-Path $root 'scripts/solution_release.py'
        $python = if ($IsWindows) { 'python' } else { 'python3' }
        $source = Join-Path $TestDrive 'release-source'
        $archive = Join-Path $TestDrive 'baseline.zip'
        $previousGlobalConfig = $env:GIT_CONFIG_GLOBAL
        $previousSystemConfig = $env:GIT_CONFIG_NOSYSTEM
        $env:GIT_CONFIG_GLOBAL = Join-Path $TestDrive 'gitconfig'
        $env:GIT_CONFIG_NOSYSTEM = '1'
        [IO.File]::WriteAllText($env:GIT_CONFIG_GLOBAL, '')

        function Invoke-FixtureGit {
            git -C $source -c user.name=Fixture -c user.email=fixture@example.invalid `
                -c core.autocrlf=false -c commit.gpgsign=false @args
            if ($LASTEXITCODE -ne 0) { throw "Fixture Git failed: $($args -join ' ')" }
        }

        function Add-FixtureRelease([string] $Version, [string] $Tag, [string] $Impact = '') {
            [IO.File]::WriteAllText((Join-Path $source 'azure.yaml'), "name: $name`nmetadata:`n  template: $name@$Version`ninfra:`n  provider: bicep`n")
            Invoke-FixtureGit add -- .
            Invoke-FixtureGit commit -qm "Fixture $Tag"
            $arguments = @('-m', 'Review local migration and permissions.')
            if ($Impact) { $arguments += @('-m', "Azd-Impact: $Impact") }
            Invoke-FixtureGit tag --no-sign -a $Tag @arguments
        }

        function Get-FixtureNotice([string] $Tag, [string] $Revision) {
            Push-Location -LiteralPath $source
            try {
                $notice = & $python -B $generator --from-tag $Tag $Revision
                if ($LASTEXITCODE -ne 0) { throw 'Release notice generation failed.' }
                $notice
            } finally { Pop-Location }
        }

        New-Item -ItemType Directory $source, (Join-Path $source '.github/workflows'),
            (Join-Path $source 'config'), (Join-Path $source 'infra') -Force | Out-Null
        Invoke-FixtureGit init -q
        [IO.File]::WriteAllText((Join-Path $source 'config/operator.json'), '{"mode":"default"}')
        [IO.File]::WriteAllText((Join-Path $source 'infra/main.json'), '{"value":"initial"}')
        [IO.File]::WriteAllText((Join-Path $source 'azd-permissions.json'), '{"permissions":[]}')
        Add-FixtureRelease '1.9.0' 'v1.9.0' 'review'
        $firstNotice = Get-FixtureNotice 'v1.9.0' (Invoke-FixtureGit rev-parse HEAD) | ConvertFrom-Json
        Add-FixtureRelease '1.10.0' 'v1.10.0'
        $baselineRevision = Invoke-FixtureGit rev-parse HEAD
        $plainTagOutput = @(Get-FixtureNotice 'v1.10.0' $baselineRevision)
        Invoke-FixtureGit archive --format=zip "--output=$archive" v1.10.0
        Add-FixtureRelease '2.0.0-rc.1' 'v2.0.0-rc.1' 'review'
        $prereleaseOutput = @(Get-FixtureNotice 'v2.0.0-rc.1' (Invoke-FixtureGit rev-parse HEAD))
        [IO.File]::WriteAllText((Join-Path $source 'infra/main.json'), '{"value":"updated"}')
        [IO.File]::WriteAllText((Join-Path $source 'azd-permissions.json'), '{"permissions":["review"]}')
        [IO.File]::WriteAllText((Join-Path $source '.github/workflows/release.yml'), 'name: Release only')
        Add-FixtureRelease '2.0.0' 'v2.0.0' 'routine'
        $targetRevision = Invoke-FixtureGit rev-parse HEAD
        $majorNotice = Get-FixtureNotice 'v2.0.0' $targetRevision | ConvertFrom-Json
    }

    AfterAll {
        $env:GIT_CONFIG_GLOBAL = $previousGlobalConfig
        $env:GIT_CONFIG_NOSYSTEM = $previousSystemConfig
    }

    It 'generates an opted-in notice for the immediate stable transition only' {
        $firstNotice.schemaVersion | Should -Be 1
        @($firstNotice.transitions).Count | Should -Be 0
        $plainTagOutput.Count | Should -Be 0
        $prereleaseOutput.Count | Should -Be 0
        $majorNotice.version | Should -Be '2.0.0'
        @($majorNotice.transitions).Count | Should -Be 1
        $transition = $majorNotice.transitions[0]
        $transition.from | Should -Be '1.10.0'
        $transition.breaking | Should -BeTrue
        $transition.permissionsChanged | Should -BeTrue
        $transition.configurationChanged | Should -BeTrue
        $transition.notes | Should -BeExactly 'Review local migration and permissions.'
        { Get-FixtureNotice 'v2.0.0' $baselineRevision } | Should -Throw
    }

    It 'rejects version metadata that differs from the opted-in release tag' {
        Add-FixtureRelease '2.0.1' 'v2.0.2' 'review'
        try {
            { Get-FixtureNotice 'v2.0.2' (Invoke-FixtureGit rev-parse HEAD) } | Should -Throw
        } finally {
            Invoke-FixtureGit checkout -q --detach $targetRevision
        }
    }

    It 'previews and applies the upgrade to a <Kind> source install while preserving settings' -ForEach @(
        @{ Kind = 'gitless'; Eol = "`r`n" }
        @{ Kind = 'git-backed'; Eol = "`n" }
    ) {
        $project = Join-Path $TestDrive $Kind
        [IO.Compression.ZipFile]::ExtractToDirectory($archive, $project)
        if ($Kind -eq 'git-backed') {
            git -C $project init -q
            if ($LASTEXITCODE -ne 0) { throw 'Cannot initialize fixture repository.' }
        }
        $manifest = Join-Path $project 'azure.yaml'
        $original = [IO.File]::ReadAllText($manifest).Replace("`r`n", "`n").Replace("`n", $Eol)
        [IO.File]::WriteAllText($manifest, $original)
        $settings = @{
            '.azure/local/.env' = 'MODE=operator-selected'
            '.azure/local/ownership.json' = '{"owner":"operator"}'
            'reports/report.json' = '{"status":"local"}'
            '.env' = 'LOCAL=operator-selected'
            '.azdignore' = 'ignore-operator-files'
            'config/operator.json' = '{"mode":"operator-selected"}'
        }
        foreach ($item in $settings.GetEnumerator()) {
            $file = Join-Path $project $item.Key
            [void] [IO.Directory]::CreateDirectory((Split-Path -Parent $file))
            [IO.File]::WriteAllText($file, $item.Value)
        }
        $infra = Join-Path $project 'infra/main.json'
        $baseInfra = [IO.File]::ReadAllText($infra)
        Push-Location -LiteralPath $project
        try {
            & $upgrader -Source $source -From v1.10.0 -To v2.0.0
            [IO.File]::ReadAllText($manifest) | Should -BeExactly $original
            [IO.File]::ReadAllText($infra) | Should -BeExactly $baseInfra

            [IO.File]::WriteAllText($infra, '{"value":"locally changed in the update hunk"}')
            { & $upgrader -Source $source -From v1.10.0 -To v2.0.0 -Apply } | Should -Throw
            [IO.File]::ReadAllText($manifest) | Should -BeExactly $original
            [IO.File]::ReadAllText($infra) | Should -BeExactly '{"value":"locally changed in the update hunk"}'

            [IO.File]::WriteAllText($infra, $baseInfra)
            & $upgrader -Source $source -From v1.10.0 -To v2.0.0 -Apply
            [IO.File]::ReadAllText($manifest) | Should -BeExactly ($original.Replace('@1.10.0', '@2.0.0'))
            [IO.File]::ReadAllText($infra) | Should -BeExactly '{"value":"updated"}'
            foreach ($item in $settings.GetEnumerator()) {
                [IO.File]::ReadAllText((Join-Path $project $item.Key)) | Should -BeExactly $item.Value
            }
            Test-Path .github/workflows/release.yml | Should -BeFalse
            (Test-Path .git) | Should -Be ($Kind -eq 'git-backed')
        } finally { Pop-Location }
    }
}
