# ReleaseVersionParity.Tests.ps1
# La version del modulo la sube Release Please, no una PR a mano (ADR 0030).
#
# Release Please escribe en el mismo commit de la PR de release la linea de ModuleVersion del
# manifiesto (updater generic, guiado por la marca x-release-please-version) y
# .release-please-manifest.json. Si una PR edita la version a mano, o borra la marca, los dos
# archivos se desfasan: el siguiente release partiria de una version equivocada o dejaria el
# .psd1 sin actualizar. Esta prueba corre en el check Pester de cada PR, tambien en la de release.

BeforeAll {
    $script:repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
    $script:psd1Path = Join-Path $script:repoRoot 'code/powershell/macss-devops.psd1'
    $script:manifestPath = Join-Path $script:repoRoot '.release-please-manifest.json'
    $script:configPath = Join-Path $script:repoRoot 'release-please-config.json'
    $script:packagePath = 'code/powershell'
}

Describe 'Version del modulo y Release Please' {
    It 'el manifiesto de Release Please existe y declara code/powershell' {
        Test-Path $script:manifestPath | Should -BeTrue
        $manifest = Get-Content $script:manifestPath -Raw | ConvertFrom-Json
        $manifest.$($script:packagePath) | Should -Not -BeNullOrEmpty
    }

    It 'ModuleVersion del .psd1 es la version del manifiesto de Release Please' {
        $manifest = Get-Content $script:manifestPath -Raw | ConvertFrom-Json
        $expected = $manifest.$($script:packagePath)
        $actual = (Import-PowerShellDataFile $script:psd1Path).ModuleVersion
        $actual | Should -Be $expected -Because 'la version la escribe Release Please en los dos archivos a la vez; no se edita a mano'
    }

    It 'la marca x-release-please-version esta en la linea de ModuleVersion y solo en ella' {
        $marked = @(Get-Content $script:psd1Path | Where-Object { $_ -match 'x-release-please-version' })
        $marked.Count | Should -Be 1
        $marked[0] | Should -Match "^\s*ModuleVersion\s*=\s*'\d+\.\d+\.\d+'\s*#\s*x-release-please-version\s*$"
    }

    It 'la configuracion actualiza el .psd1 del paquete code/powershell con el updater generic' {
        Test-Path $script:configPath | Should -BeTrue
        $config = Get-Content $script:configPath -Raw | ConvertFrom-Json
        $package = $config.packages.$($script:packagePath)
        $package | Should -Not -BeNullOrEmpty
        $package.component | Should -Be 'macss-devops'
        $generic = @($package.'extra-files' | Where-Object { $_.type -eq 'generic' -and $_.path -eq 'macss-devops.psd1' })
        $generic.Count | Should -Be 1
    }
}
