# InvokePgSchema.Taxonomy.Tests.ps1
# ADR 0002 y ADR 0019: Invoke-PgSchema expone -Init | -Plan | -Apply como modos
# excluyentes. -Bootstrap modifica a -Plan y -Apply: trabaja sobre el script de
# inicialización. -AutoApprove guarda la acción que modifica (-Apply).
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
        @{ A = 'Init'; B = 'Bootstrap' }
    ) {
        Push-Location $script:work
        try { { & $script:cmd "-$A" "-$B" } | Should -Throw }
        finally { Pop-Location }
    }

    It '-Bootstrap modifica a -Plan y a -Apply' {
        Get-SetsOf 'Bootstrap' | Sort-Object | Should -Be @('Apply', 'Plan')
    }

    It '-Bootstrap solo falla nombrando las dos formas' {
        Push-Location $script:work
        try { { Invoke-PgSchema -Bootstrap } | Should -Throw '*-Bootstrap -Plan*-Bootstrap -Apply*' }
        finally { Pop-Location }
    }

    It '-Bootstrap no acepta -Schema' {
        Push-Location $script:work
        try {
            { Invoke-PgSchema -Bootstrap -Plan -Schema ventas } | Should -Throw '*-Bootstrap no acepta -Schema*'
            { Invoke-PgSchema -Bootstrap -Apply -Schema ventas -AutoApprove } | Should -Throw '*-Bootstrap no acepta -Schema*'
        }
        finally { Pop-Location }
    }

    It '-Bootstrap -Plan no acepta -AutoApprove' {
        Push-Location $script:work
        try { { Invoke-PgSchema -Bootstrap -Plan -AutoApprove } | Should -Throw }
        finally { Pop-Location }
    }

    It '-AutoApprove solo vale en el modo que modifica' {
        Get-SetsOf 'AutoApprove' | Should -Be @('Apply')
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

    It '-Schema vale con -Plan y -Apply, no con -Init' {
        Get-SetsOf 'Schema' | Sort-Object | Should -Be @('Apply', 'Plan')
    }

    It '-EnvFile vale con -Plan y -Apply, no con -Init' {
        Get-SetsOf 'EnvFile' | Sort-Object | Should -Be @('Apply', 'Plan')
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
        $text | Should -Not -Match '\b(?:\d{1,3}\.){3}\d{1,3}\b'
        $text | Should -Not -Match '[\w.-]+@[\w-]+\.[\w.]+'
    }
}
