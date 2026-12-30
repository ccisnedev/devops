# ReleaseRetention.Tests.ps1
# Retención de releases (releases.keep, ADR 0033): la política de publish.yaml, la lectura del
# sondeo de uso, la selección de lo que se borra (función pura), el plan y el flujo con el
# servidor simulado. El borrado real, los procesos que corren desde un release viejo y el bloqueo
# se prueban en PruneReleases.container.test.sh y PublishStaticWebPrune.container.test.ps1.

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"
    . "$PSScriptRoot/../Private/DeployPlan.ps1"
    . "$PSScriptRoot/../Private/ReleaseHelpers.ps1"
    . "$PSScriptRoot/../Private/ApprovalHelpers.ps1"
    . "$PSScriptRoot/../Private/ReleaseRetention.ps1"

    # REL:<release>\t<fecha>\t<fuente>\t<KB>\t<versión>\t<problema>\t<último uso>
    function New-Rel([string]$Release, [string]$Day, [long]$KB = 1024, [string]$Active = '') {
        "REL:$Release`t2026-12-${Day}T10:00:00Z`thistory`t$KB`t1.0.0`tok`t$Active"
    }
    function New-PruneList {
        param(
            [string]$Current = 'v6',
            [string]$Previous = 'v5',
            [string[]]$Rel = @(
                (New-Rel 'v1' '01'), (New-Rel 'v2' '02'), (New-Rel 'v3' '03'),
                (New-Rel 'v4' '04'), (New-Rel 'v5' '05'), (New-Rel 'v6' '06')
            )
        )
        ConvertFrom-ReleaseListOutput -Lines (@('APPDIR:/opt/app/api', "CURRENT:$Current", "PREVIOUS:$Previous", 'HISTORY:6') + $Rel)
    }
    function New-Usage([string[]]$Lines = @()) { ConvertFrom-ReleaseUsageOutput -Lines (@($Lines) + 'USAGE:ok') }
}

Describe 'Resolve-ReleaseRetention: releases.keep de publish.yaml' {
    It 'sin la clave no hay retención (0): no se borra nada' {
        Resolve-ReleaseRetention -PublishConfig @{ runtime = @{ build = $true } } | Should -Be 0
        Resolve-ReleaseRetention -PublishConfig $null | Should -Be 0
        Resolve-ReleaseRetention -PublishConfig @{ releases = $null } | Should -Be 0
        Resolve-ReleaseRetention -PublishConfig @{ releases = @{} } | Should -Be 0
    }

    It 'lee un entero >= 2' {
        Resolve-ReleaseRetention -PublishConfig @{ releases = @{ keep = 5 } } | Should -Be 5
        Resolve-ReleaseRetention -PublishConfig @{ releases = @{ keep = 2 } } | Should -Be 2
    }

    It 'lee el valor tal como lo entrega powershell-yaml' {
        $cfg = "releases:`n  keep: 3`n" | ConvertFrom-Yaml
        Resolve-ReleaseRetention -PublishConfig $cfg | Should -Be 3
    }

    It 'por debajo de 2 falla y dice el mínimo' {
        { Resolve-ReleaseRetention -PublishConfig @{ releases = @{ keep = 1 } } } | Should -Throw '*mínimo es 2*'
        { Resolve-ReleaseRetention -PublishConfig @{ releases = @{ keep = 0 } } } | Should -Throw '*mínimo es 2*'
        { Resolve-ReleaseRetention -PublishConfig @{ releases = @{ keep = -3 } } } | Should -Throw '*mínimo es 2*'
    }

    It 'un valor que no es un entero de YAML falla' {
        { Resolve-ReleaseRetention -PublishConfig @{ releases = @{ keep = '5' } } } | Should -Throw '*entero*'
        { Resolve-ReleaseRetention -PublishConfig @{ releases = @{ keep = $true } } } | Should -Throw '*entero*'
        { Resolve-ReleaseRetention -PublishConfig @{ releases = @{ keep = 2.5 } } } | Should -Throw '*entero*'
    }

    It "'releases' que no es un mapa falla" {
        { Resolve-ReleaseRetention -PublishConfig @{ releases = 5 } } | Should -Throw '*releases*keep*'
    }
}

Describe 'ConvertFrom-ReleaseListOutput: último uso de cada release' {
    It 'lee la séptima columna (la última vez que fue current) si viene' {
        $l = ConvertFrom-ReleaseListOutput -Lines @('APPDIR:/a', 'CURRENT:v2', 'PREVIOUS:', 'HISTORY:2',
            (New-Rel 'v1' '01' 10 '2026-12-09T10:00:00Z'), (New-Rel 'v2' '02'))
        ($l.Releases | Where-Object Release -eq 'v1').LastActiveUtc | Should -Be ([datetime]::new(2026, 12, 9, 10, 0, 0, [DateTimeKind]::Utc))
        ($l.Releases | Where-Object Release -eq 'v2').LastActiveUtc | Should -Be ([datetime]::MinValue)
    }

    It 'una línea de 6 columnas (un servidor con el script anterior) sigue valiendo' {
        $l = ConvertFrom-ReleaseListOutput -Lines @('APPDIR:/a', 'CURRENT:v1', "REL:v1`t2026-12-01T10:00:00Z`thistory`t10`t1.0.0`tok")
        $l.Releases.Count | Should -Be 1
        $l.Releases[0].LastActiveUtc | Should -Be ([datetime]::MinValue)
    }
}

Describe 'ConvertFrom-ReleaseUsageOutput' {
    It 'junta los usos por release y sabe que el sondeo terminó' {
        $u = ConvertFrom-ReleaseUsageOutput -Lines @(
            "INUSE:v1`tpid 41 (node): directorio de trabajo"
            "INUSE:v1`tpm2 api: pm_cwd"
            "INUSE:v3`tsystemd api: ExecStart"
            'USAGE:ok'
        )
        $u.Known | Should -BeTrue
        $u.InUse['v1'] | Should -Be @('pid 41 (node): directorio de trabajo', 'pm2 api: pm_cwd')
        $u.InUse['v3'] | Should -Be @('systemd api: ExecStart')
    }

    It 'sin USAGE:ok el uso no se conoce' {
        (ConvertFrom-ReleaseUsageOutput -Lines @("INUSE:v1`tpid 1 (x): exe")).Known | Should -BeFalse
        (ConvertFrom-ReleaseUsageOutput -Lines @()).Known | Should -BeFalse
    }

    It 'USAGE:unknown gana aunque también venga USAGE:ok, y dice por qué' {
        $u = ConvertFrom-ReleaseUsageOutput -Lines @("USAGE:unknown`tpm2 está instalado pero no hay node para leer su lista", 'USAGE:ok')
        $u.Known | Should -BeFalse
        $u.Why | Should -Match 'node'
    }
}

Describe 'ConvertFrom-ReleaseUsageOutput: current, symlinks y carpetas a medio borrar' {
    It 'lee CURRENTPATH, LINKREL y STALE' {
        $u = ConvertFrom-ReleaseUsageOutput -Lines @(
            "CURRENTPATH:bad`t/opt/app/api/releases/v6/dist", 'LINKREL:v9link',
            "STALE:.prune-v1-77`t2048`tdead", "STALE:.prune-v2-88`t1024`talive", 'USAGE:ok')
        $u.CurrentProblem | Should -Be '/opt/app/api/releases/v6/dist'
        $u.Symlinks | Should -Be @('v9link')
        @($u.Stale).Count | Should -Be 2
        $u.Stale[0].Name | Should -Be '.prune-v1-77'
        $u.Stale[0].SizeKB | Should -Be 2048
        $u.Stale[0].Live | Should -BeFalse
        $u.Stale[1].Live | Should -BeTrue
    }

    It "CURRENTPATH:ok no es un problema" {
        (ConvertFrom-ReleaseUsageOutput -Lines @('CURRENTPATH:ok', 'USAGE:ok')).CurrentProblem | Should -Be ''
    }
}

Describe 'Select-ReleasesToPrune: qué se borra (función pura)' {
    It 'con keep 3 y 6 releases quedan 3, current y previous entre ellos, y se borran los más viejos' {
        $s = Select-ReleasesToPrune -List (New-PruneList) -Keep 3 -Usage (New-Usage)
        $s.Blocked | Should -Be ''
        $s.Delete.Release | Should -Be @('v1', 'v2', 'v3')
        $s.Retained.Release | Should -Be @('v6', 'v5', 'v4')
        $s.Retained.Release | Should -Contain 'v6'
        $s.Retained.Release | Should -Contain 'v5'
        $s.FreedKB | Should -Be (3 * 1024)
    }

    It 'dice por qué conserva cada uno' {
        $s = Select-ReleasesToPrune -List (New-PruneList) -Keep 3 -Usage (New-Usage)
        ($s.Retained | Where-Object Release -eq 'v6').Reasons | Should -Contain 'current'
        ($s.Retained | Where-Object Release -eq 'v5').Reasons | Should -Contain 'previous'
        ($s.Retained | Where-Object Release -eq 'v4').Reasons -join ' ' | Should -Match 'recientes'
    }

    It 'un release que un proceso usa no se borra aunque sea el más viejo' {
        $s = Select-ReleasesToPrune -List (New-PruneList) -Keep 3 -Usage (New-Usage @("INUSE:v1`tpid 9 (node): directorio de trabajo"))
        $s.Delete.Release | Should -Not -Contain 'v1'
        ($s.Retained | Where-Object Release -eq 'v1').Reasons -join ' ' | Should -Match 'en uso: pid 9'
        # v1 ocupa un lugar de los 3: quedan v6, v5 y v1; se borran v2, v3 y v4.
        $s.Delete.Release | Should -Be @('v2', 'v3', 'v4')
    }

    It 'los protegidos (current, previous, el recién desplegado y los que están en uso) cuentan dentro de keep' {
        $s = Select-ReleasesToPrune -List (New-PruneList) -Keep 4 -Usage (New-Usage @("INUSE:v2`tpm2 api: pm_cwd")) -Protect 'v3'
        $s.Retained.Release | Sort-Object | Should -Be @('v2', 'v3', 'v5', 'v6')
        $s.Delete.Release | Should -Be @('v1', 'v4')
    }

    It 'si los protegidos ya son más que keep, borra solo los no protegidos y lo avisa' {
        $usage = New-Usage @("INUSE:v1`tpid 1 (a): exe", "INUSE:v2`tpid 2 (b): exe")
        $s = Select-ReleasesToPrune -List (New-PruneList) -Keep 2 -Usage $usage
        $s.Delete.Release | Should -Be @('v3', 'v4')
        $s.Retained.Count | Should -Be 4
        $s.ProtectedOverflow | Should -BeTrue
    }

    It 'con tantos releases como keep (o menos) no borra nada' {
        $s = Select-ReleasesToPrune -List (New-PruneList) -Keep 6 -Usage (New-Usage)
        $s.Delete.Count | Should -Be 0
        $s.Retained.Count | Should -Be 6
        (Select-ReleasesToPrune -List (New-PruneList) -Keep 10 -Usage (New-Usage)).Delete.Count | Should -Be 0
    }

    It 'ordena por el último uso: un release al que se volvió con -RollbackTo es reciente' {
        # v1 se desplegó primero, pero fue current el día 07 (un rollback).
        $list = New-PruneList -Rel @(
            (New-Rel 'v1' '01' 1024 '2026-12-07T10:00:00Z'), (New-Rel 'v2' '02'), (New-Rel 'v3' '03'),
            (New-Rel 'v4' '04'), (New-Rel 'v5' '05'), (New-Rel 'v6' '06'))
        $s = Select-ReleasesToPrune -List $list -Keep 3 -Usage (New-Usage)
        $s.Delete.Release | Should -Be @('v2', 'v3', 'v4')
        $s.Retained.Release | Should -Contain 'v1'
    }

    It 'sin previous en el historial, el más reciente después de current se protege como previous probable' {
        $s = Select-ReleasesToPrune -List (New-PruneList -Previous '') -Keep 2 -Usage (New-Usage)
        $s.Retained.Release | Should -Be @('v6', 'v5')
        ($s.Retained | Where-Object Release -eq 'v5').Reasons -join ' ' | Should -Match 'previous probable'
        $s.Delete.Release | Should -Be @('v1', 'v2', 'v3', 'v4')
    }

    It 'previous probable no depende de que sobre un lugar de keep' {
        # v1 en uso y current ya llenan keep 2: sin previous probable, v5 se borraría.
        $s = Select-ReleasesToPrune -List (New-PruneList -Previous '') -Keep 2 -Usage (New-Usage @("INUSE:v1`tpid 9 (node): directorio de trabajo"))
        $s.Retained.Release | Should -Contain 'v5'
        $s.Delete.Release | Should -Be @('v2', 'v3', 'v4')
        $s.ProtectedOverflow | Should -BeTrue
    }

    It "'current' que no apunta exactamente a un release bloquea: no se sabe qué se sirve" {
        $u = ConvertFrom-ReleaseUsageOutput -Lines @("CURRENTPATH:bad`t/opt/app/api/releases/v6/dist", 'USAGE:ok')
        $s = Select-ReleasesToPrune -List (New-PruneList -Current 'dist') -Keep 2 -Usage $u
        $s.Blocked | Should -Match 'no apunta a un release'
        $s.Blocked | Should -Match 'v6/dist'
        $s.Delete.Count | Should -Be 0
    }

    It 'un nombre que el módulo no escribe se conserva y no ocupa un lugar de keep' {
        $list = New-PruneList -Rel @((New-Rel 'backup_2024' '01'), (New-Rel 'v1' '01'), (New-Rel 'v2' '02'), (New-Rel 'v3' '03'),
            (New-Rel 'v4' '04'), (New-Rel 'v5' '05'), (New-Rel 'v6' '06'))
        $s = Select-ReleasesToPrune -List $list -Keep 3 -Usage (New-Usage)
        $s.Delete.Release | Should -Be @('v1', 'v2', 'v3')
        $s.Retained.Release | Should -Contain 'v4'
        $s.Retained.Release | Should -Contain 'backup_2024'
        $s.ProtectedOverflow | Should -BeFalse
    }

    It 'un release que es un symlink no se borra (el borrado lo conservaría) ni ocupa un lugar de keep' {
        $list = New-PruneList -Rel @((New-Rel 'v9link' '01'), (New-Rel 'v1' '01'), (New-Rel 'v2' '02'), (New-Rel 'v3' '03'),
            (New-Rel 'v4' '04'), (New-Rel 'v5' '05'), (New-Rel 'v6' '06'))
        $s = Select-ReleasesToPrune -List $list -Keep 3 -Usage (New-Usage @('LINKREL:v9link'))
        $s.Delete.Release | Should -Be @('v1', 'v2', 'v3')
        ($s.Retained | Where-Object Release -eq 'v9link').Reasons -join ' ' | Should -Match 'symlink'
    }

    It 'las carpetas a medio borrar de un borrado que ya no corre se barren; las de uno vivo no' {
        $u = New-Usage @("STALE:.prune-v0-77`t2048`tdead", "STALE:.prune-rx-88`t1024`talive")
        $s = Select-ReleasesToPrune -List (New-PruneList) -Keep 6 -Usage $u
        $s.Delete.Count | Should -Be 0
        $s.Stale.Name | Should -Be @('.prune-v0-77')
        $s.StaleKB | Should -Be 2048
        $s.StaleLive.Name | Should -Be @('.prune-rx-88')
        $rows = ConvertTo-ReleasePruneRows -Selection $s
        $rows['A medio borrar'].Text | Should -Match '\.prune-v0-77'
        $rows['A medio borrar'].Level | Should -Be 'warn'
    }

    It 'un nombre que el módulo no escribe nunca se borra' {
        $list = New-PruneList -Rel @((New-Rel 'bad name' '01'), (New-Rel '-rf' '01'), (New-Rel 'v5' '05'), (New-Rel 'v6' '06'))
        $s = Select-ReleasesToPrune -List $list -Keep 2 -Usage (New-Usage)
        $s.Delete.Count | Should -Be 0
        ($s.Retained | Where-Object Release -eq '-rf').Reasons -join ' ' | Should -Match 'nombre'
    }

    It 'sin saber qué releases están en uso no borra nada' {
        $s = Select-ReleasesToPrune -List (New-PruneList) -Keep 2 -Usage (ConvertFrom-ReleaseUsageOutput -Lines @("USAGE:unknown`tpm2 sin node"))
        $s.Blocked | Should -Match 'en uso'
        $s.Delete.Count | Should -Be 0
    }

    It "sin 'current' symlink, o sin respuesta del servidor, no borra nada" {
        (Select-ReleasesToPrune -List (New-PruneList -Current 'notlink') -Keep 2 -Usage (New-Usage)).Blocked | Should -Match 'current'
        (Select-ReleasesToPrune -List (New-PruneList -Current 'none') -Keep 2 -Usage (New-Usage)).Blocked | Should -Match 'current'
        $none = ConvertFrom-ReleaseListOutput -Lines @('ssh: connect to host 192.0.2.1 port 22: Connection refused')
        (Select-ReleasesToPrune -List $none -Keep 2 -Usage (New-Usage)).Blocked | Should -Match 'no respondió'
    }

    It 'keep por debajo de 2 no borra nada' {
        (Select-ReleasesToPrune -List (New-PruneList) -Keep 1 -Usage (New-Usage)).Delete.Count | Should -Be 0
        (Select-ReleasesToPrune -List (New-PruneList) -Keep 0 -Usage (New-Usage)).Delete.Count | Should -Be 0
    }

    It 'sin releases no hay nada que borrar ni bloqueo' {
        $l = ConvertFrom-ReleaseListOutput -Lines @('APPDIR:/a', 'RELEASES:none')
        $s = Select-ReleasesToPrune -List $l -Keep 2 -Usage (New-Usage)
        $s.Blocked | Should -Be ''
        $s.Delete.Count | Should -Be 0
    }
}

Describe 'Get-ReleaseListAfterDeploy: el plan simula el estado después del despliegue' {
    It 'el release nuevo pasa a current, el actual a previous, y el más viejo sobra' {
        $after = Get-ReleaseListAfterDeploy -List (New-PruneList) -Release 'v7'
        $after.Current | Should -Be 'v7'
        $after.Previous | Should -Be 'v6'
        $after.Releases[0].Release | Should -Be 'v7'
        $s = Select-ReleasesToPrune -List $after -Keep 3 -Usage (New-Usage) -Protect 'v7'
        $s.Retained.Release | Should -Be @('v7', 'v6', 'v5')
        $s.Delete.Release | Should -Be @('v1', 'v2', 'v3', 'v4')
    }

    It 'un redespliegue del mismo release no cambia previous ni duplica el release' {
        $after = Get-ReleaseListAfterDeploy -List (New-PruneList) -Release 'v6'
        $after.Current | Should -Be 'v6'
        $after.Previous | Should -Be 'v5'
        @($after.Releases | Where-Object Release -eq 'v6').Count | Should -Be 1
    }

    It 'redesplegar un release viejo lo vuelve reciente' {
        $after = Get-ReleaseListAfterDeploy -List (New-PruneList) -Release 'v1'
        $s = Select-ReleasesToPrune -List $after -Keep 3 -Usage (New-Usage) -Protect 'v1'
        $s.Retained.Release | Should -Be @('v1', 'v6', 'v5')
    }

    It 'el primer despliegue (sin current) deja el release nuevo como único current' {
        $l = ConvertFrom-ReleaseListOutput -Lines @('APPDIR:/a', 'RELEASES:none')
        $after = Get-ReleaseListAfterDeploy -List $l -Release 'v1'
        $after.Current | Should -Be 'v1'
        $after.CurrentState | Should -Be 'link'
        (Select-ReleasesToPrune -List $after -Keep 2 -Usage (New-Usage)).Delete.Count | Should -Be 0
    }
}

Describe 'Get-ReleasePruneLines y ConvertTo-ReleasePruneRows' {
    It 'las líneas nombran cada release que se borra, su tamaño y el total liberado' {
        $s = Select-ReleasesToPrune -List (New-PruneList) -Keep 3 -Usage (New-Usage)
        $text = (Get-ReleasePruneLines -Selection $s).Text -join "`n"
        $text | Should -Match 'v1'
        $text | Should -Match '3\.0 MB|3 MB'
        $text | Should -Match 'current'
    }

    It 'sin nada que borrar lo dice' {
        $s = Select-ReleasesToPrune -List (New-PruneList) -Keep 8 -Usage (New-Usage)
        (Get-ReleasePruneLines -Selection $s).Text -join "`n" | Should -Match 'no sobra ninguno'
    }

    It 'las filas del plan: bloqueado es error solo si se pide (el comando propio)' {
        $s = Select-ReleasesToPrune -List (New-PruneList -Current 'notlink') -Keep 2 -Usage (New-Usage)
        $rows = ConvertTo-ReleasePruneRows -Selection $s
        @($rows.Values | Where-Object { $_.Level -eq 'error' }).Count | Should -Be 0
        $rows = ConvertTo-ReleasePruneRows -Selection $s -BlockedIsError
        @($rows.Values | Where-Object { $_.Level -eq 'error' }).Count | Should -Be 1
    }
}

Describe 'Invoke-ReleasePruneCommand: -PruneReleases con el servidor simulado' {
    BeforeAll {
        function Read-SSHConfig { }
        $script:target = [pscustomobject]@{
            Cmdlet = 'Publish-NodeApi'; Name = 'api'; Server = 'srv'; AppDir = '/opt/app/api'; Kind = 'NodeApi'
            CheckPlaceholders = @{ '__ENTRYPOINT__' = 'dist/main.js' }; UseSudo = $false; Unit = 'api'
            EnvFile = '.env.production'
            Ssh = [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' }
        }
        $script:probe = @('APPDIR:/opt/app/api', 'CURRENT:v6', 'PREVIOUS:v5', 'HISTORY:6',
            (New-Rel 'v1' '01'), (New-Rel 'v2' '02'), (New-Rel 'v3' '03'),
            (New-Rel 'v4' '04'), (New-Rel 'v5' '05'), (New-Rel 'v6' '06'),
            "INUSE:v2`tpid 7 (node): directorio de trabajo", 'USAGE:ok')
    }

    BeforeEach {
        $script:sent = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-RemoteScriptCapture {
            $script:sent.Add($ScriptContent)
            if ($ScriptContent -match 'Prune-Releases\.sh') {
                return [pscustomobject]@{ ExitCode = 0; Lines = @("PRUNED:v1`t1024", "PRUNED:v3`t1024", "PRUNED:v4`t1024") }
            }
            return $script:probe
        }
        Mock Save-DeployPlan { 'plan.md' }
        Mock Show-DeployPlan { }
        Mock Write-Host { }
        Mock Confirm-MacssChange { $true }
    }

    It 'sin -Apply solo muestra el plan: no corre el script que borra' {
        $plan = Invoke-ReleasePruneCommand -Mode PrunePlan -Target $script:target -Keep 3 -ProjectRoot $TestDrive
        $plan.Prune.Delete.Release | Should -Be @('v1', 'v3', 'v4')
        @($script:sent | Where-Object { $_ -match 'Prune-Releases\.sh' }).Count | Should -Be 0
        Should -Invoke Save-DeployPlan -Times 1
    }

    It 'el sondeo pide el uso de los procesos (y la unidad de systemd)' {
        Invoke-ReleasePruneCommand -Mode PrunePlan -Target $script:target -Keep 3 -ProjectRoot $TestDrive | Out-Null
        $script:sent[0] | Should -Match 'MACSS_USAGE="1"'
        $script:sent[0] | Should -Match 'MACSS_UNIT="api"'
    }

    It 'plan y apply borran los mismos releases (ADR 0009)' {
        $plan = Invoke-ReleasePruneCommand -Mode PrunePlan -Target $script:target -Keep 3 -ProjectRoot $TestDrive
        $script:sent.Clear()
        $res = Invoke-ReleasePruneCommand -Mode PruneApply -Target $script:target -Keep 3 -ProjectRoot $TestDrive -AutoApprove
        $pruneScript = $script:sent | Where-Object { $_ -match 'Prune-Releases\.sh' } | Select-Object -First 1
        $pruneScript | Should -Match ('RELEASES="' + ($plan.Prune.Delete.Release -join ' ') + '"')
        $pruneScript | Should -Match 'EXPECTED_CURRENT="v6"'
        $res.Pruned | Should -Be @('v1', 'v3', 'v4')
    }

    It 'con el bloqueo tomado falla y no dice que borró' {
        Mock Invoke-RemoteScriptCapture {
            if ($ScriptContent -match 'Prune-Releases\.sh') { return [pscustomobject]@{ ExitCode = 75; Lines = @('ERROR: otra operación') } }
            return $script:probe
        }
        { Invoke-ReleasePruneCommand -Mode PruneApply -Target $script:target -Keep 3 -ProjectRoot $TestDrive -AutoApprove } |
            Should -Throw '*otra operación*'
    }

    It 'si algún borrado falla, el comando falla y dice cuál quedó' {
        Mock Invoke-RemoteScriptCapture {
            if ($ScriptContent -match 'Prune-Releases\.sh') {
                return [pscustomobject]@{ ExitCode = 5; Lines = @("PRUNED:v1`t1024", "FAILED:v3`tPermission denied") }
            }
            return $script:probe
        }
        { Invoke-ReleasePruneCommand -Mode PruneApply -Target $script:target -Keep 3 -ProjectRoot $TestDrive -AutoApprove } |
            Should -Throw '*v3*'
    }

    It 'cancelar la confirmación no borra nada' {
        Mock Confirm-MacssChange { $false }
        Invoke-ReleasePruneCommand -Mode PruneApply -Target $script:target -Keep 3 -ProjectRoot $TestDrive | Out-Null
        @($script:sent | Where-Object { $_ -match 'Prune-Releases\.sh' }).Count | Should -Be 0
    }

    It 'sin política (keep 0) falla y dice cómo declararla' {
        { Invoke-ReleasePruneCommand -Mode PrunePlan -Target $script:target -Keep 0 -ProjectRoot $TestDrive } |
            Should -Throw '*releases.keep*-Keep*'
    }

    It 'el tamaño liberado sale del sondeo, no de un segundo du' {
        Mock Invoke-RemoteScriptCapture {
            $script:sent.Add($ScriptContent)
            if ($ScriptContent -match 'Prune-Releases\.sh') { return [pscustomobject]@{ ExitCode = 0; Lines = @('PRUNED:v1', 'PRUNED:v3', 'PRUNED:v4') } }
            return $script:probe
        }
        $res = Invoke-ReleasePruneCommand -Mode PruneApply -Target $script:target -Keep 3 -ProjectRoot $TestDrive -AutoApprove
        $res.FreedKB | Should -Be 3072
    }

    It 'sin releases que sobren pero con carpetas a medio borrar, -Apply corre el script para barrerlas' {
        Mock Invoke-RemoteScriptCapture {
            $script:sent.Add($ScriptContent)
            if ($ScriptContent -match 'Prune-Releases\.sh') { return [pscustomobject]@{ ExitCode = 0; Lines = @('SWEPT:.prune-v0-77') } }
            return @($script:probe | Where-Object { $_ -ne 'USAGE:ok' }) + @("STALE:.prune-v0-77`t2048`tdead", 'USAGE:ok')
        }
        $res = Invoke-ReleasePruneCommand -Mode PruneApply -Target $script:target -Keep 6 -ProjectRoot $TestDrive -AutoApprove
        $pruneScript = $script:sent | Where-Object { $_ -match 'Prune-Releases\.sh' } | Select-Object -First 1
        $pruneScript | Should -Match 'RELEASES=""'
        $res.Swept | Should -Be @('.prune-v0-77')
        $res.FreedKB | Should -Be 2048
    }

    It "'current' que no apunta a un release: -Apply falla sin correr el script" {
        Mock Invoke-RemoteScriptCapture {
            $script:sent.Add($ScriptContent)
            return @($script:probe | Where-Object { $_ -ne 'USAGE:ok' }) + @("CURRENTPATH:bad`t/opt/app/api/releases/v6/dist", 'USAGE:ok')
        }
        { Invoke-ReleasePruneCommand -Mode PruneApply -Target $script:target -Keep 3 -ProjectRoot $TestDrive -AutoApprove } |
            Should -Throw '*no apunta a un release*'
        @($script:sent | Where-Object { $_ -match 'Prune-Releases\.sh' }).Count | Should -Be 0
    }

    It 'el código 4 del script (current no es un release) se explica' {
        $msg = Get-ReleasePruneFailure -Result ([pscustomobject]@{ ExitCode = 4; Lines = @(); Failed = @{} }) -Target $script:target
        $msg | Should -Match 'no apunta a un release'
    }
}

Describe 'Add-ReleasePrunePlanSection: el plan de un despliegue' {
    It "un 'current' que no apunta a un release no bloquea el plan: el despliegue lo deja bien" {
        Mock Invoke-RemoteScriptCapture {
            @('APPDIR:/opt/app/api', 'CURRENT:live', 'PREVIOUS:', 'HISTORY:6',
                (New-Rel 'v1' '01'), (New-Rel 'v2' '02'), (New-Rel 'v3' '03'), (New-Rel 'v4' '04'), (New-Rel 'v5' '05'), (New-Rel 'v6' '06'),
                "CURRENTPATH:bad`t/opt/app/api/releases/v6", "INUSE:v6`tlo sirve 'current'", 'USAGE:ok')
        }
        $target = [pscustomobject]@{
            Cmdlet = 'Publish-NodeApi'; Name = 'api'; Server = 'srv'; AppDir = '/opt/app/api'; Kind = 'NodeApi'
            CheckPlaceholders = @{ '__ENTRYPOINT__' = 'dist/main.js' }; UseSudo = $false; Unit = ''
            EnvFile = '.env'; Ssh = [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' }
        }
        $plan = [pscustomobject]@{ Sections = [ordered]@{}; Actions = @() }
        Add-ReleasePrunePlanSection -Plan $plan -Target $target -Keep 3 -Release 'v7'
        $rows = $plan.Sections['Retención de releases']
        $rows.Contains('Bloqueo') | Should -BeFalse
        $rows.Keys | Should -Contain 'Borrar v1'
        $rows['Se conservan'] | Should -Match 'v6'
    }
}

Describe 'Get-ReleaseListLines: -ShowReleases muestra las carpetas a medio borrar' {
    It 'nombra cada .prune-* y si su borrado sigue vivo' {
        $list = ConvertFrom-ReleaseListOutput -Lines @('APPDIR:/opt/app/api', 'CURRENT:v6', 'PREVIOUS:v5', 'HISTORY:6',
            (New-Rel 'v5' '05'), (New-Rel 'v6' '06'), "STALE:.prune-v1-77`t2048`tdead", "STALE:.prune-v2-88`t1024`talive")
        $text = (Get-ReleaseListLines -List $list -Cmdlet 'Publish-NodeApi' -Name 'api' -Server 'srv' -EnvFile '.env').Text -join "`n"
        $text | Should -Match '\.prune-v1-77'
        $text | Should -Match '\.prune-v2-88'
        $text | Should -Match 'PruneReleases'
    }
}

Describe 'Invoke-PostDeployPrune: después de un despliegue que verificó' {
    BeforeAll {
        $script:target = [pscustomobject]@{
            Cmdlet = 'Publish-StaticWeb'; Name = 'web'; Server = 'srv'; AppDir = '/var/www/web'; Kind = 'StaticWeb'
            CheckPlaceholders = @{ '__MANIFEST__' = 'macss-release.json' }; UseSudo = $false; Unit = ''
            EnvFile = '.env'
            Ssh = [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' }
        }
        $script:probe = @('APPDIR:/var/www/web', 'CURRENT:v6', 'PREVIOUS:v5', 'HISTORY:6',
            (New-Rel 'v1' '01'), (New-Rel 'v2' '02'), (New-Rel 'v3' '03'),
            (New-Rel 'v4' '04'), (New-Rel 'v5' '05'), (New-Rel 'v6' '06'), 'USAGE:ok')
    }
    BeforeEach {
        $script:sent = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { }
        Mock Write-Warning { }
    }

    It 'sin releases.keep no toca el servidor (regresión: nada se borra)' {
        Mock Invoke-RemoteScriptCapture { $script:sent.Add($ScriptContent); $script:probe }
        Invoke-PostDeployPrune -Target $script:target -Keep 0 -Release 'v6' | Out-Null
        $script:sent.Count | Should -Be 0
    }

    It 'borra los que sobran, protegiendo el release recién desplegado' {
        Mock Invoke-RemoteScriptCapture {
            $script:sent.Add($ScriptContent)
            if ($ScriptContent -match 'Prune-Releases\.sh') { return [pscustomobject]@{ ExitCode = 0; Lines = @("PRUNED:v1`t1024", "PRUNED:v2`t1024", "PRUNED:v3`t1024") } }
            return $script:probe
        }
        $r = Invoke-PostDeployPrune -Target $script:target -Keep 3 -Release 'v6'
        $r.Pruned | Should -Be @('v1', 'v2', 'v3')
        $s = $script:sent | Where-Object { $_ -match 'Prune-Releases\.sh' }
        $s | Should -Match 'PROTECT="v6"'
        $s | Should -Match 'EXPECTED_CURRENT="v6"'
    }

    It 'un fallo del borrado (bloqueo, permisos, ssh) avisa y no tira el despliegue' {
        Mock Invoke-RemoteScriptCapture {
            if ($ScriptContent -match 'Prune-Releases\.sh') { return [pscustomobject]@{ ExitCode = 75; Lines = @() } }
            return $script:probe
        }
        { Invoke-PostDeployPrune -Target $script:target -Keep 3 -Release 'v6' } | Should -Not -Throw
        Should -Invoke Write-Warning -Times 1

        Mock Invoke-RemoteScriptCapture { throw 'ssh: connection reset' }
        { Invoke-PostDeployPrune -Target $script:target -Keep 3 -Release 'v6' } | Should -Not -Throw
    }

    It "si 'current' ya no es el release desplegado (otro despliegue), no borra nada" {
        Mock Invoke-RemoteScriptCapture {
            $script:sent.Add($ScriptContent)
            return ($script:probe -replace '^CURRENT:v6$', 'CURRENT:v9')
        }
        Invoke-PostDeployPrune -Target $script:target -Keep 3 -Release 'v6' | Out-Null
        @($script:sent | Where-Object { $_ -match 'Prune-Releases\.sh' }).Count | Should -Be 0
        Should -Invoke Write-Warning -Times 1
    }
}

Describe 'Los cmdlets exponen -PruneReleases y declaran releases.keep en el template' {
    BeforeAll {
        Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    }
    AfterAll { Remove-Module macss-devops -ErrorAction SilentlyContinue }

    It '<Cmdlet>: -PruneReleases y -Keep viven en sus propios conjuntos; -PruneReleases sin -Apply es el plan' -ForEach @(
        @{ Cmdlet = 'Publish-NodeApi' }, @{ Cmdlet = 'Publish-DartApi' }, @{ Cmdlet = 'Publish-StaticWeb' }
    ) {
        $cmd = Get-Command $Cmdlet
        $cmd.Parameters['PruneReleases'].SwitchParameter | Should -BeTrue
        $cmd.Parameters['PruneReleases'].ParameterSets.Keys | Sort-Object | Should -Be @('PruneApply', 'PrunePlan')
        $cmd.Parameters['Keep'].ParameterSets.Keys | Sort-Object | Should -Be @('PruneApply', 'PrunePlan')
        $cmd.Parameters['Apply'].ParameterSets.Keys | Should -Contain 'PruneApply'
        $cmd.Parameters['AutoApprove'].ParameterSets.Keys | Should -Contain 'PruneApply'
        $cmd.Parameters['EnvFile'].ParameterSets.Keys | Should -Contain 'PrunePlan'
        $cmd.Parameters['Plan'].ParameterSets.Keys | Should -Contain 'PrunePlan'
        ($cmd.ParameterSets | Where-Object Name -eq 'PrunePlan').Parameters |
            Where-Object Name -eq 'Apply' | Should -BeNullOrEmpty
    }

    It '<Cmdlet>: -Keep exige un mínimo de 2' -ForEach @(
        @{ Cmdlet = 'Publish-NodeApi' }, @{ Cmdlet = 'Publish-DartApi' }, @{ Cmdlet = 'Publish-StaticWeb' }
    ) {
        $range = (Get-Command $Cmdlet).Parameters['Keep'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateRangeAttribute] }
        $range.MinRange | Should -Be 2
    }

    It 'el template de <Name> declara releases.keep: 5' -ForEach @(
        @{ Name = 'Publish-NodeApi' }, @{ Name = 'Publish-DartApi' }, @{ Name = 'Publish-StaticWeb' }
    ) {
        $tpl = Get-Content (Join-Path $PSScriptRoot "../Resources/$Name/templates/publish.yaml") -Raw
        Resolve-ReleaseRetention -PublishConfig ($tpl | ConvertFrom-Yaml) | Should -Be 5
    }
}

Describe 'Cableado: la retención corre después de la verificación del despliegue' {
    It '<File>: Invoke-PostDeployPrune va después del healthcheck/verificación y antes del mensaje de éxito' -ForEach @(
        @{ File = 'Publish-NodeApi.ps1'; Check = 'Invoke-NodeHealthcheck'; Done = 'Deploy completado' }
        @{ File = 'Publish-DartApi.ps1'; Check = 'Healthcheck falló en'; Done = 'Deploy completado' }
        @{ File = 'Publish-StaticWeb.ps1'; Check = 'la verificación falló'; Done = 'Publicado:' }
    ) {
        $src = Get-Content (Join-Path $PSScriptRoot "../Functions/$File") -Raw
        $check = $src.IndexOf($Check)
        $prune = $src.IndexOf('Invoke-PostDeployPrune')
        $done = $src.IndexOf($Done)
        $check | Should -BeGreaterThan 0
        $prune | Should -BeGreaterThan $check
        $done | Should -BeGreaterThan $prune
    }
}
