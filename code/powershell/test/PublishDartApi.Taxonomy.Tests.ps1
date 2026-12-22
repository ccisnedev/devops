# PublishDartApi.Taxonomy.Tests.ps1
# ADR 0002 / ADR 0022: Publish-DartApi expone la taxonomia Init/Plan/Apply con -AutoApprove,
# y los mismos modos auxiliares que Publish-NodeApi (-AllowDirty, -PushShared, -EnvFile).

BeforeAll {
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    $script:cmd = Get-Command Publish-DartApi
}

Describe "Publish-DartApi taxonomy (ADR 0002)" {

    It "is exported by the module" { $script:cmd | Should -Not -BeNullOrEmpty }

    It "exposes -Init" { $script:cmd.Parameters.ContainsKey('Init') | Should -BeTrue }
    It "exposes -Plan" { $script:cmd.Parameters.ContainsKey('Plan') | Should -BeTrue }
    It "exposes -Apply" { $script:cmd.Parameters.ContainsKey('Apply') | Should -BeTrue }
    It "exposes -AutoApprove" { $script:cmd.Parameters.ContainsKey('AutoApprove') | Should -BeTrue }
    It "exposes -AllowDirty" { $script:cmd.Parameters.ContainsKey('AllowDirty') | Should -BeTrue }
    It "exposes -EnvFile as a string" {
        $script:cmd.Parameters.ContainsKey('EnvFile') | Should -BeTrue
        $script:cmd.Parameters['EnvFile'].ParameterType | Should -Be ([string])
    }

    It "does not carry the retired -Publish / -DeployReport aliases (ADR 0012)" {
        $script:cmd.Parameters['Apply'].Aliases | Should -Not -Contain 'Publish'
        $script:cmd.Parameters['Plan'].Aliases | Should -Not -Contain 'DeployReport'
    }

    It "defaults to the Apply parameter set" {
        $script:cmd.DefaultParameterSet | Should -Be 'Apply'
    }
    It "places -AutoApprove in the Apply and PushShared sets" {
        $script:cmd.Parameters['AutoApprove'].ParameterSets.Keys | Should -Contain 'Apply'
        $script:cmd.Parameters['AutoApprove'].ParameterSets.Keys | Should -Contain 'PushShared'
    }
    It "places -AllowDirty only in the Apply set" {
        $script:cmd.Parameters['AllowDirty'].ParameterSets.Keys | Should -Contain 'Apply'
        $script:cmd.Parameters['AllowDirty'].ParameterSets.Keys | Should -Not -Contain 'Plan'
    }
    It "makes -EnvFile available to Apply, Plan and PushShared but not Init" {
        $sets = $script:cmd.Parameters['EnvFile'].ParameterSets.Keys
        $sets | Should -Contain 'Apply'
        $sets | Should -Contain 'Plan'
        $sets | Should -Contain 'PushShared'
        $sets | Should -Not -Contain 'Init'
    }
    It "puts -PushShared in its own parameter set" {
        $script:cmd.Parameters['PushShared'].ParameterSets.Keys | Should -Contain 'PushShared'
    }
    It "does NOT introduce a -Force switch" {
        $script:cmd.Parameters.ContainsKey('Force') | Should -BeFalse
    }

    It "has help in Spanish (synopsis and examples)" {
        $help = Get-Help Publish-DartApi
        $help.Synopsis | Should -Match 'Dart'
        @($help.Examples.Example).Count | Should -BeGreaterThan 1
    }
}

Describe "Publish-DartApi body hygiene — no local var collides with a [switch] param" {
    # Mismo guard que Publish-NodeApi: $plan (local) colisiona con [switch]$Plan porque
    # PowerShell no distingue mayusculas.
    BeforeAll {
        $fnPath = "$PSScriptRoot/../Functions/Publish-DartApi.ps1"
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($fnPath, [ref]$null, [ref]$null)
        $fnAst = $ast.Find({
                param($n)
                $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Publish-DartApi'
            }, $true)

        $script:switchParams = @(
            $fnAst.Body.ParamBlock.Parameters |
                Where-Object { $_.StaticType -eq [System.Management.Automation.SwitchParameter] } |
                ForEach-Object { $_.Name.VariablePath.UserPath }
        )
        $script:assignedNames = @(
            $fnAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true) |
                ForEach-Object { $_.Left } |
                Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] } |
                ForEach-Object { $_.VariablePath.UserPath }
        )
    }

    It "detects the cmdlet's [switch] parameters" {
        $script:switchParams | Should -Contain 'Plan'
        $script:switchParams | Should -Contain 'Apply'
    }

    It "assigns no local variable named like a [switch] parameter (case-insensitive)" {
        $collisions = @(
            $script:assignedNames | Where-Object {
                $name = $_
                @($script:switchParams | Where-Object { $_ -ieq $name }).Count -gt 0
            } | Select-Object -Unique
        )
        $collisions | Should -BeNullOrEmpty
    }
}

Describe "Publish-DartApi template (publish.yaml)" {
    BeforeAll {
        $script:tpl = Join-Path $PSScriptRoot '../Resources/Publish-DartApi/templates/publish.yaml'
        Import-Module powershell-yaml -ErrorAction SilentlyContinue
    }

    It "exists" { Test-Path $script:tpl | Should -BeTrue }

    It "defaults to pm2 and bin/server.dart" {
        $cfg = Get-Content $script:tpl -Raw | ConvertFrom-Yaml
        $cfg.runtime.processManager | Should -Be 'pm2'
        $cfg.runtime.entrypoint | Should -Be 'bin/server.dart'
    }

    It "declares health retries/interval and an empty api.basePath" {
        $cfg = Get-Content $script:tpl -Raw | ConvertFrom-Yaml
        $cfg.health.retries | Should -Be 6
        $cfg.health.interval | Should -Be 3
        "$($cfg.api.basePath)" | Should -Be ''
    }

    It "leaves the name override commented out (default comes from pubspec.yaml)" {
        $cfg = Get-Content $script:tpl -Raw | ConvertFrom-Yaml
        $cfg.ContainsKey('name') | Should -BeFalse
        (Get-Content $script:tpl -Raw) | Should -Match '(?m)^# name: myapi'
    }

    It "carries no server key (the target lives in the env file, ADR 0004)" {
        $cfg = Get-Content $script:tpl -Raw | ConvertFrom-Yaml
        $cfg.ContainsKey('server') | Should -BeFalse
    }
}

Describe "Publish-DartApi -Init" {
    BeforeEach {
        $script:proj = Join-Path ([IO.Path]::GetTempPath()) ("dartinit_" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:proj | Out-Null
        Push-Location $script:proj
    }
    AfterEach {
        Pop-Location
        Remove-Item $script:proj -Recurse -Force -ErrorAction SilentlyContinue
    }

    It "fails without pubspec.yaml" {
        { Publish-DartApi -Init 6>$null } | Should -Throw '*pubspec.yaml*'
    }

    It "writes publish.yaml, .env and .env.production with the deploy key and PORT (no NODE_ENV)" {
        Set-Content pubspec.yaml "name: myapi`nversion: 1.0.0`n"
        Publish-DartApi -Init 6>$null
        Test-Path publish.yaml | Should -BeTrue
        foreach ($f in '.env', '.env.production') {
            $c = Get-Content $f -Raw
            $c | Should -Match 'MACSS_DEPLOY_SSH_ALIAS='
            $c | Should -Match 'PORT=8080'
            $c | Should -Not -Match 'NODE_ENV'
        }
        (Get-Content .gitignore -Raw) | Should -Match '\.env\.production'
    }

    It "keeps an existing .env.production and only adds the deploy key" {
        Set-Content pubspec.yaml "name: myapi`nversion: 1.0.0`n"
        Set-Content .env.production "PORT=9090`n"
        Publish-DartApi -Init 6>$null
        $c = Get-Content .env.production -Raw
        $c | Should -Match 'PORT=9090'
        $c | Should -Match 'MACSS_DEPLOY_SSH_ALIAS='
    }

    It "refuses to overwrite an existing publish.yaml" {
        Set-Content pubspec.yaml "name: myapi`nversion: 1.0.0`n"
        Set-Content publish.yaml "runtime: {}`n"
        { Publish-DartApi -Init 6>$null } | Should -Throw '*Ya existe publish.yaml*'
    }
}
