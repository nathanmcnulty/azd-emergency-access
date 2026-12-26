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

    It 'rejects every missing required file before staging in <mode>' -ForEach @(
        @{ mode = 'function-scheduled'; trigger = 'TimerRemediation' }
        @{ mode = 'sentinel-function'; trigger = 'HttpRemediation' }
    ) {
        $source = Join-Path $TestDrive "incomplete-$mode"
        $destination = Join-Path $TestDrive "package-$mode"
        $required = 'host.json', 'profile.ps1', 'requirements.psd1', 'shared/EmergencyAccess.Remediation.psm1',
                    "$trigger/function.json", "$trigger/run.ps1"
        foreach ($file in $required) {
            $path = Join-Path $source $file
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $path))
            Set-Content -LiteralPath $path -Value 'fixture'
        }
        foreach ($file in $required) {
            $path = Join-Path $source $file
            Remove-Item -LiteralPath $path
            { New-FunctionPackage -SourcePath $source -Mode $mode -DestinationPath $destination } |
                Should -Throw "Missing required Function package file: $file"
            Test-Path -LiteralPath $destination | Should -BeFalse
            Set-Content -LiteralPath $path -Value 'fixture'
        }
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

    It 'packages exactly the runtime files from clean and dirty sources in <mode>' -ForEach @(
        @{ mode = 'function-scheduled'; trigger = 'TimerRemediation' }
        @{ mode = 'sentinel-function'; trigger = 'HttpRemediation' }
    ) {
        $env:AZD_DEPLOYMENT_MODE = $mode
        $scripts = Join-Path $TestDrive "$mode/scripts"
        $functions = Join-Path $TestDrive "$mode/src/functions"
        [void][IO.Directory]::CreateDirectory($scripts)
        foreach ($name in 'Deploy-Function.ps1', 'Function.Package.psm1') {
            Copy-Item -LiteralPath "$PSScriptRoot/../scripts/$name" -Destination $scripts
        }
        $common = 'host.json', 'profile.ps1', 'requirements.psd1', 'shared/EmergencyAccess.Remediation.psm1'
        $selected = $common + "$trigger/function.json" + "$trigger/run.ps1"
        foreach ($file in $common + @('TimerRemediation/function.json', 'TimerRemediation/run.ps1',
                                      'HttpRemediation/function.json', 'HttpRemediation/run.ps1')) {
            $target = Join-Path $functions $file
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $target))
            Copy-Item -LiteralPath (Join-Path $sourcePath $file) -Destination $target
        }
        $expected = @{}
        foreach ($file in $selected) {
            $expected[$file] = (Get-FileHash -LiteralPath (Join-Path $sourcePath $file)).Hash
        }
        $manifest = 'Modules/Microsoft.Graph.Authentication/2.32.0/Microsoft.Graph.Authentication.psd1'
        $expected[$manifest] = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('@{}')))
        Mock Save-Module {
            $directory = [IO.Directory]::CreateDirectory((Join-Path $Path "$Name/$RequiredVersion"))
            [IO.File]::WriteAllText((Join-Path $directory.FullName "$Name.psd1"), '@{}')
        }
        function az {
            $args[0..3] | Should -BeExactly @('functionapp', 'deployment', 'source', 'config-zip')
            $archivePath = $args[([array]::IndexOf($args, '--src') + 1)]
            Copy-Item -LiteralPath $archivePath -Destination $capture
            Set-Variable -Name LASTEXITCODE -Value 0 -Scope 1
        }

        foreach ($case in 'clean', 'dirty') {
            if ($case -eq 'dirty') {
                foreach ($file in 'local.settings.json', 'debug.log', 'shared/local.settings.json', 'shared/debug.log',
                                  'shared/unused.psm1', "$trigger/local.settings.json", "$trigger/debug.log", "$trigger/run.ps1.bak") {
                    Set-Content -LiteralPath (Join-Path $functions $file) -Value 'synthetic leftover'
                }
            }
            $capture = Join-Path $TestDrive "$mode-$case.zip"
            & "$scripts/Deploy-Function.ps1"
            $archive = [IO.Compression.ZipFile]::OpenRead($capture)
            try {
                @($archive.Entries.FullName | Sort-Object) | Should -BeExactly @($expected.Keys | Sort-Object)
                foreach ($entry in $archive.Entries) {
                    $stream = $entry.Open()
                    try { (Get-FileHash -InputStream $stream).Hash | Should -BeExactly $expected[$entry.FullName] }
                    finally { $stream.Dispose() }
                }
            }
            finally { $archive.Dispose() }
        }
        Should -Invoke Save-Module -Exactly -Times 2 -ParameterFilter {
            $Name -eq 'Microsoft.Graph.Authentication' -and $RequiredVersion -eq '2.32.0'
        }
    }

    It 'submits a readable Function ZIP without changing staged source files in <mode>' -ForEach @(
        @{ mode = 'function-scheduled'; trigger = 'TimerRemediation'; excluded = 'HttpRemediation' }
        @{ mode = 'sentinel-function'; trigger = 'HttpRemediation'; excluded = 'TimerRemediation' }
    ) {
        $env:AZD_DEPLOYMENT_MODE = $mode
        Mock Save-Module {
            $moduleDirectory = Join-Path $Path "$Name/$RequiredVersion"
            $null = [IO.Directory]::CreateDirectory($moduleDirectory)
            [IO.File]::WriteAllText((Join-Path $moduleDirectory "$Name.psd1"), '@{}')
            $executable = Join-Path $moduleDirectory 'fixture.sh'
            [IO.File]::WriteAllText($executable, '# synthetic')
            $staging = Split-Path -Parent $Path
            $emptyDirectory = [IO.Directory]::CreateDirectory((Join-Path $staging 'empty-fixture'))
            if ($IsLinux -or $IsMacOS) {
                [IO.File]::SetUnixFileMode($executable, [IO.UnixFileMode]'UserRead,UserWrite,UserExecute')
                [IO.File]::SetUnixFileMode((Join-Path $staging 'host.json'), [IO.UnixFileMode]'UserRead,UserWrite')
                [IO.File]::SetUnixFileMode($emptyDirectory.FullName, [IO.UnixFileMode]'UserRead,UserWrite,UserExecute')
            }
        }

        function az {
            $archivePath = $args[([array]::IndexOf($args, '--src') + 1)]
            $staging = Join-Path (Split-Path -Parent $archivePath) 'content'
            if ($IsLinux -or $IsMacOS) {
                [IO.File]::GetUnixFileMode((Join-Path $staging 'host.json')) |
                    Should -Be ([IO.UnixFileMode]'UserRead,UserWrite')
                [IO.File]::GetUnixFileMode((Join-Path $staging 'empty-fixture')) |
                    Should -Be ([IO.UnixFileMode]'UserRead,UserWrite,UserExecute')
            }
            $readMode = [int][IO.UnixFileMode]'GroupRead,OtherRead'
            $executeMode = [int][IO.UnixFileMode]'GroupExecute,OtherExecute'
            $archive = [IO.Compression.ZipFile]::OpenRead($archivePath)
            try {
                $archive.GetEntry("$trigger/function.json") | Should -Not -BeNullOrEmpty
                $archive.GetEntry("$excluded/function.json") | Should -BeNullOrEmpty
                $archive.GetEntry('empty-fixture/') | Should -Not -BeNullOrEmpty
                foreach ($entry in $archive.Entries) {
                    if ($IsLinux -or $IsMacOS) {
                        $permissions = $entry.ExternalAttributes -shr 16
                        ($permissions -band $readMode) | Should -Be $readMode
                        if ($entry.FullName.EndsWith('/') -or $entry.Name -eq 'fixture.sh') {
                            ($permissions -band $executeMode) | Should -Be $executeMode
                        }
                    }
                    if (-not $entry.FullName.EndsWith('/')) {
                        $stagedHash = (Get-FileHash -LiteralPath (Join-Path $staging $entry.FullName)).Hash
                        $stream = $entry.Open()
                        try { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)) | Should -Be $stagedHash }
                        finally { $stream.Dispose() }
                    }
                }
            }
            finally { $archive.Dispose() }
            Set-Content -LiteralPath (Join-Path $TestDrive 'submitted-archive.txt') -Value $archivePath
            Set-Variable -Name LASTEXITCODE -Value 0 -Scope 1
        }

        & "$PSScriptRoot/../scripts/Deploy-Function.ps1"
        $submittedArchive = Get-Content -LiteralPath (Join-Path $TestDrive 'submitted-archive.txt')
        Test-Path -LiteralPath (Split-Path -Parent $submittedArchive) | Should -BeFalse
    }
}
