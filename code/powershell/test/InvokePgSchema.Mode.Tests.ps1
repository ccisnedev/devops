# InvokePgSchema.Mode.Tests.ps1
# Issue #163: el modo lo decide el valor de -Apply, no su presencia. -Apply:$false
# se comporta como -Plan. Sin Docker, sin red y sin base: la sesión y pgschema se simulan.

BeforeAll {
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    Import-Module powershell-yaml -ErrorAction Stop

    $script:work = Join-Path ([IO.Path]::GetTempPath()) ("pgs-mode-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path (Join-Path $script:work 'plans') | Out-Null
    Set-Content -LiteralPath (Join-Path $script:work 'pgschema.yaml') -Value @"
database: demo
image: pgschema/pgschema@sha256:$('a' * 64)
init: init.sql
schemas:
  - name: ventas
    file: ventas.sql
"@
    Set-Content -LiteralPath (Join-Path $script:work 'init.sql') -Value 'select 1;'
    Set-Content -LiteralPath (Join-Path $script:work 'ventas.sql') -Value 'select 1;'
    Set-Content -LiteralPath (Join-Path $script:work '.env') -Value @"
PGHOST=localhost
PGUSER=deploy
PGPASSWORD=x
PGINIT_USER=admin
PGINIT_PASSWORD=x
"@
}

AfterAll {
    Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-PgSchema decide el modo por el valor de -Apply' {

    BeforeEach {
        $script:applied = $false
        Mock -ModuleName macss-devops Show-MacssBanner { }
        Mock -ModuleName macss-devops Write-Host { }
        Mock -ModuleName macss-devops New-PgSchemaSession { @{ Id = 'prueba'; Plan = 'prueba-plan'; Plans = (Join-Path $PWD 'plans'); Stage = "$PWD" } }
        Mock -ModuleName macss-devops Remove-PgSchemaSession { }
        Mock -ModuleName macss-devops Lock-PgSchemaDeploy { }
        Mock -ModuleName macss-devops Sync-PgSchemaPlanDatabase { }
        Mock -ModuleName macss-devops Get-PgSchemaRiskyStep { }
        Mock -ModuleName macss-devops Get-PgSchemaBlockedTypeChange { }
        Mock -ModuleName macss-devops Test-PgSchemaPostApply { }
        Mock -ModuleName macss-devops Confirm-MacssChange { $true }
        # El plan propone cambios hasta que se aplica; después sale vacío.
        Mock -ModuleName macss-devops Invoke-PgSchemaTool {
            if ($Action -eq 'apply') { $script:applied = $true }
            $text = if ($script:applied) { 'No changes detected.' } else { 'Plan: 1 to add.' }
            [pscustomobject]@{ ExitCode = 0; Output = @($text) }
        }
        # -Bootstrap: el ensayo y la aplicación se distinguen por -Rollback.
        Mock -ModuleName macss-devops Get-PgSchemaInitVariable { }
        Mock -ModuleName macss-devops Get-PgSchemaBootstrapScript { 'select 1;' }
        Mock -ModuleName macss-devops Invoke-PgSchemaDocker { [pscustomobject]@{ ExitCode = 0; Output = @() } }
        Mock -ModuleName macss-devops Invoke-PgSchemaSql {
            $mark = & (Get-Module macss-devops) { $script:PgSchemaBootstrapMark }
            [pscustomobject]@{ ExitCode = 0; Output = @($mark) }
        }
        Push-Location $script:work
    }

    AfterEach { Pop-Location }

    It '<Name> no aplica nada' -ForEach @(
        @{ Name = 'sin modo'; Arguments = @{} }
        @{ Name = '-Plan'; Arguments = @{ Plan = $true } }
        @{ Name = '-Apply:$false'; Arguments = @{ Apply = $false } }
        @{ Name = '-Apply:$false -AutoApprove'; Arguments = @{ Apply = $false; AutoApprove = $true } }
    ) {
        Invoke-PgSchema @Arguments
        Should -Invoke -ModuleName macss-devops Invoke-PgSchemaTool -Times 1 -Exactly -ParameterFilter { $Action -eq 'plan' }
        Should -Invoke -ModuleName macss-devops Invoke-PgSchemaTool -Times 0 -Exactly -ParameterFilter { $Action -eq 'apply' }
        Should -Invoke -ModuleName macss-devops Lock-PgSchemaDeploy -Times 0 -Exactly
        Should -Invoke -ModuleName macss-devops Confirm-MacssChange -Times 0 -Exactly
    }

    It '<Name> aplica' -ForEach @(
        @{ Name = '-Apply'; Arguments = @{ Apply = [switch]::Present } }
        @{ Name = '-Apply:$true'; Arguments = @{ Apply = $true } }
    ) {
        Invoke-PgSchema @Arguments
        Should -Invoke -ModuleName macss-devops Invoke-PgSchemaTool -Times 1 -Exactly -ParameterFilter { $Action -eq 'apply' }
        Should -Invoke -ModuleName macss-devops Lock-PgSchemaDeploy -Times 1 -Exactly
        Should -Invoke -ModuleName macss-devops Confirm-MacssChange -Times 1 -Exactly
    }

    It '-Bootstrap <Name> ensaya y deshace' -ForEach @(
        @{ Name = '-Plan'; Arguments = @{ Plan = $true } }
        @{ Name = '-Apply:$false'; Arguments = @{ Apply = $false } }
    ) {
        Invoke-PgSchema -Bootstrap @Arguments
        Should -Invoke -ModuleName macss-devops Get-PgSchemaBootstrapScript -Times 1 -Exactly -ParameterFilter { [bool]$Rollback }
        Should -Invoke -ModuleName macss-devops Lock-PgSchemaDeploy -Times 0 -Exactly
        Should -Invoke -ModuleName macss-devops Confirm-MacssChange -Times 0 -Exactly
    }

    It '-Bootstrap -Apply confirma los cambios' {
        Invoke-PgSchema -Bootstrap -Apply
        Should -Invoke -ModuleName macss-devops Get-PgSchemaBootstrapScript -Times 1 -Exactly -ParameterFilter { -not $Rollback }
        Should -Invoke -ModuleName macss-devops Lock-PgSchemaDeploy -Times 1 -Exactly
        Should -Invoke -ModuleName macss-devops Confirm-MacssChange -Times 1 -Exactly
    }
}
