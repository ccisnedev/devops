# PublishCloudRun.Taxonomy.Tests.ps1
# ADR 0002 y ADR 0020: Publish-CloudRun expone -Init | -Plan | -Apply | -Rollback como modos
# excluyentes. -Traffic solo vale con -Apply y en el rango 1 a 100.
# Los intentos inválidos fallan al enlazar parámetros, antes de ejecutar nada.

BeforeAll {
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    $script:cmd = Get-Command Publish-CloudRun

    $script:work = Join-Path ([IO.Path]::GetTempPath()) ("cr-tax-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $script:work | Out-Null

    function Get-SetsOf([string]$Param) { @($script:cmd.Parameters[$Param].ParameterSets.Keys) }
}

AfterAll {
    Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Publish-CloudRun taxonomía (ADR 0002 y 0020)' {

    It 'declara los cuatro conjuntos de modos' {
        $names = @($script:cmd.ParameterSets | ForEach-Object Name)
        $names | Sort-Object | Should -Be @('Apply', 'Init', 'Plan', 'Rollback')
    }

    It 'el modo por omisión es Plan, que no modifica nada' {
        $script:cmd.DefaultParameterSet | Should -Be 'Plan'
    }

    It '-<Mode> es obligatorio y pertenece solo a su propio conjunto' -ForEach @(
        @{ Mode = 'Init' }, @{ Mode = 'Plan' }, @{ Mode = 'Apply' }, @{ Mode = 'Rollback' }
    ) {
        $p = $script:cmd.Parameters[$Mode]
        $p.SwitchParameter | Should -BeTrue
        @($p.ParameterSets.Keys) | Should -Be @($Mode)
        $p.ParameterSets[$Mode].IsMandatory | Should -BeTrue
    }

    It 'no admite dos modos a la vez (<A> con <B>)' -ForEach @(
        @{ A = 'Plan'; B = 'Apply' }
        @{ A = 'Apply'; B = 'Rollback' }
        @{ A = 'Plan'; B = 'Rollback' }
        @{ A = 'Init'; B = 'Apply' }
    ) {
        Push-Location $script:work
        try { { & $script:cmd "-$A" "-$B" } | Should -Throw }
        finally { Pop-Location }
    }

    Context '-Traffic' {
        It 'pertenece solo al conjunto Apply' {
            Get-SetsOf 'Traffic' | Should -Be @('Apply')
        }

        It 'es un entero con rango de 1 a 100 y 100 por omisión' {
            $p = $script:cmd.Parameters['Traffic']
            $p.ParameterType | Should -Be ([int])
            $range = $p.Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateRangeAttribute] }
            $range.MinRange | Should -Be 1
            $range.MaxRange | Should -Be 100
        }

        It '-Traffic <N> con -Apply se rechaza al enlazar' -ForEach @(@{ N = 0 }, @{ N = 101 }, @{ N = -5 }) {
            Push-Location $script:work
            try { { Publish-CloudRun -Apply -Traffic $N } | Should -Throw '*Traffic*' }
            finally { Pop-Location }
        }

        It '-Traffic no se acepta con -<Mode>' -ForEach @(
            @{ Mode = 'Plan' }, @{ Mode = 'Rollback' }, @{ Mode = 'Init' }
        ) {
            Push-Location $script:work
            try { { & $script:cmd "-$Mode" -Traffic 50 } | Should -Throw }
            finally { Pop-Location }
        }
    }

    It '-AutoApprove vale con -Apply y -Rollback, no con -Plan ni -Init' {
        Get-SetsOf 'AutoApprove' | Sort-Object | Should -Be @('Apply', 'Rollback')
    }

    It '-AllowDirty vale con -Plan y -Apply, no con -Rollback' {
        Get-SetsOf 'AllowDirty' | Sort-Object | Should -Be @('Apply', 'Plan')
    }

    It '-EnvFile vale con -Plan, -Apply y -Rollback, no con -Init' {
        Get-SetsOf 'EnvFile' | Sort-Object | Should -Be @('Apply', 'Plan', 'Rollback')
    }
}

Describe 'Publish-CloudRun -Init (genera los archivos del proyecto)' {

    BeforeEach {
        $script:dest = Join-Path $script:work ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:dest | Out-Null
    }

    It 'crea cloudrun.yaml, deploy/service.yaml y .env.example en la carpeta actual' {
        Push-Location $script:dest
        try { Publish-CloudRun -Init | Out-Null }
        finally { Pop-Location }
        foreach ($f in 'cloudrun.yaml', 'deploy/service.yaml', '.env.example') {
            Join-Path $script:dest $f | Should -Exist
        }
    }

    It 'no sobrescribe un archivo que ya existe' {
        New-Item -ItemType Directory -Path (Join-Path $script:dest 'deploy') | Out-Null
        $mine = Join-Path $script:dest 'deploy/service.yaml'
        Set-Content -LiteralPath $mine -Value 'mio: true'
        Push-Location $script:dest
        try { Publish-CloudRun -Init | Out-Null }
        finally { Pop-Location }
        (Get-Content -LiteralPath $mine -Raw).Trim() | Should -Be 'mio: true'
        Join-Path $script:dest 'cloudrun.yaml' | Should -Exist
    }

    It 'la plantilla generada no declara tráfico (lo administra el cmdlet)' {
        Push-Location $script:dest
        try { Publish-CloudRun -Init | Out-Null }
        finally { Pop-Location }
        Get-Content -LiteralPath (Join-Path $script:dest 'deploy/service.yaml') -Raw | Should -Not -Match '(?m)^\s*traffic\s*:'
    }

    It 'la plantilla expande sin variables huérfanas con el env file de ejemplo' {
        Push-Location $script:dest
        try { Publish-CloudRun -Init | Out-Null }
        finally { Pop-Location }
        $template = Get-Content -LiteralPath (Join-Path $script:dest 'deploy/service.yaml') -Raw
        $values = @{ IMAGE = 'i'; REVISION = 'r'; APP_VERSION = '1' }
        foreach ($line in Get-Content -LiteralPath (Join-Path $script:dest '.env.example')) {
            if ($line -match '^([A-Z_]+)=(.+)$') { $values[$Matches[1]] = $Matches[2] }
        }
        $out = InModuleScope macss-devops -Parameters @{ T = $template; V = $values } { param($T, $V) Expand-CloudRunTemplate -Template $T -Values $V }
        $out | Should -Not -Match '\$\{'
    }
}
