# PublishAppGoogle.Taxonomy.Tests.ps1
# ADR 0002 y ADR 0028: Publish-AppGoogle expone -Plan | -Apply como modos excluyentes, con el
# mismo contrato que Publish-FirebaseHosting. -AutoApprove solo vale con -Apply.
# Los intentos inválidos fallan al enlazar parámetros, antes de ejecutar nada.

BeforeAll {
    Get-Module 'macss-devops' -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    $script:cmd = Get-Command Publish-AppGoogle -Module macss-devops

    $script:work = Join-Path ([IO.Path]::GetTempPath()) ("ag-tax-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $script:work | Out-Null

    function Get-SetsOf([string]$Param) { @($script:cmd.Parameters[$Param].ParameterSets.Keys) }
}

AfterAll {
    Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Publish-AppGoogle taxonomía (ADR 0002 y 0028)' {

    It 'el módulo lo exporta' {
        (Get-Module 'macss-devops').ExportedCommands.Keys | Should -Contain 'Publish-AppGoogle'
    }

    It 'declara solo los conjuntos Plan y Apply, y el modo por omisión es Plan' {
        @($script:cmd.ParameterSets | ForEach-Object Name) | Sort-Object | Should -Be @('Apply', 'Plan')
        $script:cmd.DefaultParameterSet | Should -Be 'Plan'
    }

    It '-<Mode> es obligatorio y pertenece solo a su propio conjunto' -ForEach @(
        @{ Mode = 'Plan' }, @{ Mode = 'Apply' }
    ) {
        $p = $script:cmd.Parameters[$Mode]
        $p.SwitchParameter | Should -BeTrue
        @($p.ParameterSets.Keys) | Should -Be @($Mode)
        $p.ParameterSets[$Mode].IsMandatory | Should -BeTrue
    }

    It 'no admite <Name>' -ForEach @(
        @{ Name = '-Plan con -Apply'; Params = @{ Plan = $true; Apply = $true; Bundle = 'app.aab' } }
        @{ Name = '-AutoApprove con -Plan'; Params = @{ Plan = $true; AutoApprove = $true; Bundle = 'app.aab' } }
    ) {
        Push-Location $script:work
        try { { Publish-AppGoogle @Params } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException]) }
        finally { Pop-Location }
    }

    It '-AutoApprove vale solo con -Apply' {
        Get-SetsOf 'AutoApprove' | Should -Be @('Apply')
    }

    It '-EnvFile vale con -Plan y -Apply y es .env por omisión' {
        Get-SetsOf 'EnvFile' | Sort-Object | Should -Be @('Apply', 'Plan')
        $param = $script:cmd.ScriptBlock.Ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'EnvFile' }
        $param.DefaultValue.Value | Should -Be '.env'
    }

    It '-Bundle es obligatorio con -Plan y con -Apply' {
        foreach ($mode in 'Plan', 'Apply') {
            $script:cmd.Parameters['Bundle'].ParameterSets[$mode].IsMandatory | Should -BeTrue
        }
    }

    It 'el destino sale del env file, no de parámetros (<Name>)' -ForEach @(
        @{ Name = 'Track' }, @{ Name = 'PackageName' }, @{ Name = 'Status' }, @{ Name = 'Rollout' }
    ) {
        $script:cmd.Parameters.ContainsKey($Name) | Should -BeFalse
    }

    It 'la ayuda tiene sinopsis y ejemplos' {
        $help = Get-Help Publish-AppGoogle -Full
        $help.Synopsis | Should -Not -BeNullOrEmpty
        @($help.Examples.Example).Count | Should -BeGreaterOrEqual 2
    }
}
