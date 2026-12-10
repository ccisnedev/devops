# InvokePgSchema.Taxonomy.Tests.ps1
# ADR 0002 y ADR 0019: Invoke-PgSchema expone -Init | -Bootstrap | -Plan | -Apply como
# modos excluyentes. -AutoApprove guarda las acciones que modifican (-Bootstrap, -Apply).
# -Dump, -Script y la ejecución por WSL se retiraron sin andamiaje (ADR 0012).
# Los intentos de combinación inválida fallan al enlazar parámetros, antes de ejecutar nada.

BeforeAll {
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    $script:cmd = Get-Command Invoke-PgSchema

    $script:work = Join-Path ([IO.Path]::GetTempPath()) ("pgs-tax-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $script:work | Out-Null

    function Get-ModeSets { $script:cmd.ParameterSets | ForEach-Object Name }
    function Get-SetsOf([string]$Param) { @($script:cmd.Parameters[$Param].ParameterSets.Keys) }
}

AfterAll {
    Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-PgSchema taxonomía (ADR 0002 y 0019)' {

    It 'declara los cuatro conjuntos de modos' {
        Get-ModeSets | Should -Contain 'Init'
        Get-ModeSets | Should -Contain 'Bootstrap'
        Get-ModeSets | Should -Contain 'Plan'
        Get-ModeSets | Should -Contain 'Apply'
        @(Get-ModeSets).Count | Should -Be 4
    }

    It 'el modo por omisión es Plan, que no modifica nada' {
        $script:cmd.DefaultParameterSet | Should -Be 'Plan'
    }

    It '-<Mode> es obligatorio y pertenece solo a su propio conjunto' -ForEach @(
        @{ Mode = 'Init' }, @{ Mode = 'Bootstrap' }, @{ Mode = 'Plan' }, @{ Mode = 'Apply' }
    ) {
        $p = $script:cmd.Parameters[$Mode]
        $p.SwitchParameter | Should -BeTrue
        @($p.ParameterSets.Keys) | Should -Be @($Mode)
        $p.ParameterSets[$Mode].IsMandatory | Should -BeTrue
    }

    It 'no admite dos modos a la vez (<A> con <B>)' -ForEach @(
        @{ A = 'Plan'; B = 'Apply' }
        @{ A = 'Plan'; B = 'Bootstrap' }
        @{ A = 'Apply'; B = 'Bootstrap' }
        @{ A = 'Init'; B = 'Apply' }
    ) {
        Push-Location $script:work
        try { { & $script:cmd "-$A" "-$B" } | Should -Throw }
        finally { Pop-Location }
    }

    It '-AutoApprove solo vale en los modos que modifican' {
        Get-SetsOf 'AutoApprove' | Sort-Object | Should -Be @('Apply', 'Bootstrap')
    }

    It '-AutoApprove no se acepta con -Plan' {
        Push-Location $script:work
        try { { Invoke-PgSchema -Plan -AutoApprove } | Should -Throw }
        finally { Pop-Location }
    }

    It '-AutoApprove no se acepta con -Init' {
        Push-Location $script:work
        try { { Invoke-PgSchema -Init -AutoApprove } | Should -Throw }
        finally { Pop-Location }
    }

    It '-Schema vale con -Plan y -Apply, no con -Bootstrap ni -Init' {
        Get-SetsOf 'Schema' | Sort-Object | Should -Be @('Apply', 'Plan')
    }

    It '-EnvFile vale con -Bootstrap, -Plan y -Apply, no con -Init' {
        Get-SetsOf 'EnvFile' | Sort-Object | Should -Be @('Apply', 'Bootstrap', 'Plan')
    }

    It '-EnvFile no se acepta con -Init (no toca la red)' {
        Push-Location $script:work
        try { { Invoke-PgSchema -Init -EnvFile .env } | Should -Throw }
        finally { Pop-Location }
    }

    It 'ya no existe <Name>' -ForEach @(
        @{ Name = 'Dump' }, @{ Name = 'Script' }, @{ Name = 'Wsl' }, @{ Name = 'Distro' }
    ) {
        $script:cmd.Parameters.ContainsKey($Name) | Should -BeFalse
    }

    It '-Dump y -Script se rechazan al invocar' -ForEach @(
        @{ Name = 'Dump' }, @{ Name = 'Script' }
    ) {
        Push-Location $script:work
        try { { & $script:cmd "-$Name" } | Should -Throw }
        finally { Pop-Location }
    }
}

Describe 'Invoke-PgSchema -Init (genera los archivos del proyecto)' {

    BeforeEach {
        $script:dest = Join-Path $script:work ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:dest | Out-Null
    }

    It 'crea pgschema.yaml, pgschema.toml, init.sql y .env.example en la carpeta actual' {
        Push-Location $script:dest
        try { Invoke-PgSchema -Init | Out-Null }
        finally { Pop-Location }
        foreach ($f in 'pgschema.yaml', 'pgschema.toml', 'init.sql', '.env.example') {
            Join-Path $script:dest $f | Should -Exist
        }
    }

    It 'no sobrescribe un archivo que ya existe' {
        $mine = Join-Path $script:dest 'pgschema.yaml'
        Set-Content -LiteralPath $mine -Value 'database: mia'
        Push-Location $script:dest
        try { Invoke-PgSchema -Init | Out-Null }
        finally { Pop-Location }
        (Get-Content -LiteralPath $mine -Raw).Trim() | Should -Be 'database: mia'
        Join-Path $script:dest 'init.sql' | Should -Exist
    }

    It 'no crea ningún env file real, solo el ejemplo' {
        Push-Location $script:dest
        try { Invoke-PgSchema -Init | Out-Null }
        finally { Pop-Location }
        Join-Path $script:dest '.env' | Should -Not -Exist
    }

    It 'las plantillas no contienen valores de un proyecto real' {
        Push-Location $script:dest
        try { Invoke-PgSchema -Init | Out-Null }
        finally { Pop-Location }
        $text = (Get-ChildItem -LiteralPath $script:dest -Force -File | Get-Content -Raw) -join "`n"
        $text | Should -Match '<base>'
        $text | Should -Not -Match 'cacsi|santa isabel'
    }
}
