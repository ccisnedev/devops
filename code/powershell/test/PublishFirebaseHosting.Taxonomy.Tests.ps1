# PublishFirebaseHosting.Taxonomy.Tests.ps1
# ADR 0002 y ADR 0021: Publish-FirebaseHosting expone -Plan | -Apply como modos excluyentes,
# con el mismo contrato que Publish-CloudRun. -AutoApprove solo vale con -Apply.
# Los intentos inválidos fallan al enlazar parámetros, antes de ejecutar nada.

BeforeAll {
    Get-Module 'macss-devops' -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    $script:cmd = Get-Command Publish-FirebaseHosting -Module macss-devops

    $script:work = Join-Path ([IO.Path]::GetTempPath()) ("fh-tax-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $script:work | Out-Null

    function Get-SetsOf([string]$Param) { @($script:cmd.Parameters[$Param].ParameterSets.Keys) }
}

AfterAll {
    Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Publish-FirebaseHosting taxonomía (ADR 0002 y 0021)' {

    It 'el módulo lo exporta' {
        (Get-Module 'macss-devops').ExportedCommands.Keys | Should -Contain 'Publish-FirebaseHosting'
    }

    It 'declara solo los conjuntos Plan y Apply' {
        @($script:cmd.ParameterSets | ForEach-Object Name) | Sort-Object | Should -Be @('Apply', 'Plan')
    }

    It 'el modo por omisión es Plan, que no modifica nada' {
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

    It 'no admite -Plan con -Apply' {
        Push-Location $script:work
        try { { Publish-FirebaseHosting -Plan -Apply } | Should -Throw }
        finally { Pop-Location }
    }

    It 'no tiene -Init, -Rollback ni canales de vista previa (fuera de alcance)' -ForEach @(
        @{ Name = 'Init' }, @{ Name = 'Rollback' }, @{ Name = 'Channel' }
    ) {
        $script:cmd.Parameters.ContainsKey($Name) | Should -BeFalse
    }

    It '-AutoApprove vale solo con -Apply' {
        Get-SetsOf 'AutoApprove' | Should -Be @('Apply')
    }

    It '-AutoApprove con -Plan se rechaza al enlazar' {
        Push-Location $script:work
        try { { Publish-FirebaseHosting -Plan -AutoApprove } | Should -Throw }
        finally { Pop-Location }
    }

    It '-AllowDirty vale con -Plan y -Apply, como en Publish-CloudRun' {
        Get-SetsOf 'AllowDirty' | Sort-Object | Should -Be @('Apply', 'Plan')
    }

    It '-EnvFile vale con -Plan y -Apply y es .env por omisión' {
        Get-SetsOf 'EnvFile' | Sort-Object | Should -Be @('Apply', 'Plan')
        $ast = $script:cmd.ScriptBlock.Ast
        $param = $ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'EnvFile' }
        $param.DefaultValue.Value | Should -Be '.env'
    }

    It 'la ayuda tiene sinopsis y ejemplos' {
        $help = Get-Help Publish-FirebaseHosting -Full
        $help.Synopsis | Should -Not -BeNullOrEmpty
        @($help.Examples.Example).Count | Should -BeGreaterOrEqual 2
    }
}
