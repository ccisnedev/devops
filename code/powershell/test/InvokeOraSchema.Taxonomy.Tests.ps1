# InvokeOraSchema.Taxonomy.Tests.ps1
# ADR 0002 y ADR 0025: Invoke-OraSchema expone -Init | -Plan | -Apply como modos
# excluyentes. -AutoApprove guarda la acción que modifica (-Apply).
# Los intentos de combinación inválida fallan al enlazar parámetros, antes de ejecutar nada.

BeforeAll {
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    $script:cmd = Get-Command Invoke-OraSchema

    $script:work = Join-Path ([IO.Path]::GetTempPath()) ("ora-tax-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $script:work | Out-Null

    function Get-ModeSets { $script:cmd.ParameterSets | ForEach-Object Name }
    function Get-SetsOf([string]$Param) { @($script:cmd.Parameters[$Param].ParameterSets.Keys) }
}

AfterAll {
    Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-OraSchema taxonomía (ADR 0002 y 0025)' {

    It 'declara los tres conjuntos de modos' {
        Get-ModeSets | Sort-Object | Should -Be @('Apply', 'Init', 'Plan')
    }

    It 'el modo por omisión es Plan, que no modifica nada' {
        $script:cmd.DefaultParameterSet | Should -Be 'Plan'
        $script:cmd.Parameters['Plan'].ParameterSets['Plan'].IsMandatory | Should -BeFalse
    }

    It '-<Mode> pertenece solo a su propio conjunto' -ForEach @(
        @{ Mode = 'Init' }, @{ Mode = 'Plan' }, @{ Mode = 'Apply' }
    ) {
        $p = $script:cmd.Parameters[$Mode]
        $p.SwitchParameter | Should -BeTrue
        @($p.ParameterSets.Keys) | Should -Be @($Mode)
    }

    It '-Init y -Apply son obligatorios en su conjunto' -ForEach @(@{ Mode = 'Init' }, @{ Mode = 'Apply' }) {
        $script:cmd.Parameters[$Mode].ParameterSets[$Mode].IsMandatory | Should -BeTrue
    }

    It 'no admite dos modos a la vez (<A> con <B>)' -ForEach @(
        @{ A = 'Plan'; B = 'Apply' }
        @{ A = 'Init'; B = 'Plan' }
        @{ A = 'Init'; B = 'Apply' }
    ) {
        Push-Location $script:work
        try { { & $script:cmd "-$A" "-$B" } | Should -Throw }
        finally { Pop-Location }
    }

    It '-AutoApprove solo vale en el modo que modifica' {
        Get-SetsOf 'AutoApprove' | Should -Be @('Apply')
    }

    It '-AutoApprove no se acepta con -<Mode>' -ForEach @(@{ Mode = 'Plan' }, @{ Mode = 'Init' }) {
        Push-Location $script:work
        try { { & $script:cmd "-$Mode" -AutoApprove } | Should -Throw }
        finally { Pop-Location }
    }

    It '-<Name> vale con -Plan y -Apply, no con -Init' -ForEach @(@{ Name = 'Schema' }, @{ Name = 'EnvFile' }) {
        Get-SetsOf $Name | Sort-Object | Should -Be @('Apply', 'Plan')
    }

    It '-EnvFile no se acepta con -Init (no toca la red)' {
        Push-Location $script:work
        try { { Invoke-OraSchema -Init -EnvFile .env } | Should -Throw }
        finally { Pop-Location }
    }

    It 'el env file por omisión es .env' {
        $ast = $script:cmd.ScriptBlock.Ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'EnvFile' }
        $ast.DefaultValue.Value | Should -Be '.env'
    }

    It 'no tiene un modo que borre ni uno que salte la confirmación fuera de -Apply' -ForEach @(
        @{ Name = 'Force' }, @{ Name = 'Drop' }, @{ Name = 'Prune' }, @{ Name = 'WhatIf' }
    ) {
        $script:cmd.Parameters.ContainsKey($Name) | Should -BeFalse
    }

    It 'sin oraschema.yaml falla diciendo cómo crearlo' {
        Push-Location $script:work
        try { { Invoke-OraSchema -Plan } | Should -Throw '*oraschema.yaml*Invoke-OraSchema -Init*' }
        finally { Pop-Location }
    }
}

Describe 'Invoke-OraSchema -Init (genera los archivos del proyecto)' {

    BeforeEach {
        $script:dest = Join-Path $script:work ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:dest | Out-Null
    }

    It 'crea oraschema.yaml y .env.example en la carpeta actual' {
        Push-Location $script:dest
        try { Invoke-OraSchema -Init | Out-Null }
        finally { Pop-Location }
        foreach ($f in 'oraschema.yaml', '.env.example') { Join-Path $script:dest $f | Should -Exist }
    }

    It 'no sobrescribe un archivo que ya existe' {
        $mine = Join-Path $script:dest 'oraschema.yaml'
        Set-Content -LiteralPath $mine -Value 'schemas: []'
        Push-Location $script:dest
        try { Invoke-OraSchema -Init | Out-Null }
        finally { Pop-Location }
        (Get-Content -LiteralPath $mine -Raw).Trim() | Should -Be 'schemas: []'
        Join-Path $script:dest '.env.example' | Should -Exist
    }

    It 'no crea ningún env file real, solo el ejemplo' {
        Push-Location $script:dest
        try { Invoke-OraSchema -Init | Out-Null }
        finally { Pop-Location }
        Join-Path $script:dest '.env' | Should -Not -Exist
    }

    It 'las plantillas no contienen valores de un proyecto real' {
        Push-Location $script:dest
        try { Invoke-OraSchema -Init | Out-Null }
        finally { Pop-Location }
        $text = (Get-ChildItem -LiteralPath $script:dest -Force -File | Get-Content -Raw) -join "`n"
        $text | Should -Match '<ESQUEMA>'
        $text | Should -Not -Match '\b(?:\d{1,3}\.){3}\d{1,3}\b'
        $text | Should -Not -Match '[\w.-]+@[\w-]+\.[\w.]+'
    }
}
