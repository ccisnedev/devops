# ReleaseHelpers.Tests.ps1
# -ShowReleases y -RollbackTo (ADR 0026): lectura del sondeo, resolución de 'previous', el
# listado con su ayuda y el plan del rollback. Sin servidor: el cambio real de 'current', el
# bloqueo y la vuelta automática se prueban en PublishStaticWebRollback.container.test.ps1.

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"
    . "$PSScriptRoot/../Private/DeployPlan.ps1"
    . "$PSScriptRoot/../Private/ReleaseHelpers.ps1"

    function New-Probe {
        param(
            [string]$Current = 'v1.0.2+ccc3333',
            [string]$Previous = 'v1.0.1+bbb2222',
            [int]$History = 3,
            [string[]]$Rel = @(
                "REL:v1.0.0+aaa1111`t2026-12-20T10:00:00Z`thistory`t2048`t1.0.0`tok"
                "REL:v1.0.1+bbb2222`t2026-12-21T10:00:00Z`thistory`t2048`t1.0.1`tok"
                "REL:v1.0.2+ccc3333`t2026-12-22T10:00:00Z`thistory`t2048`t1.0.2`tok"
            )
        )
        $cur = if ($Current -in 'none', 'notlink') { $Current } else { $Current }
        @('APPDIR:/var/www/web', "CURRENT:$cur", "PREVIOUS:$Previous", "HISTORY:$History") + $Rel
    }
}

Describe 'ConvertFrom-ReleaseListOutput' {
    It 'lee current, previous, historial y releases, del más reciente al más antiguo' {
        $l = ConvertFrom-ReleaseListOutput -Lines (New-Probe)
        $l.Reachable | Should -BeTrue
        $l.AppDir | Should -Be '/var/www/web'
        $l.CurrentState | Should -Be 'link'
        $l.Current | Should -Be 'v1.0.2+ccc3333'
        $l.Previous | Should -Be 'v1.0.1+bbb2222'
        $l.HistoryCount | Should -Be 3
        $l.Releases.Release | Should -Be @('v1.0.2+ccc3333', 'v1.0.1+bbb2222', 'v1.0.0+aaa1111')
        $l.Releases[0].SizeKB | Should -Be 2048
        $l.Releases[0].Version | Should -Be '1.0.2'
        $l.Releases[0].Problem | Should -Be ''
    }

    It 'sin APPDIR el servidor no respondió' {
        (ConvertFrom-ReleaseListOutput -Lines @('ssh: connect to host 192.0.2.1 port 22: Connection refused')).Reachable | Should -BeFalse
    }

    It 'RELEASES:none deja la lista vacía' {
        $l = ConvertFrom-ReleaseListOutput -Lines @('APPDIR:/var/www/web', 'RELEASES:none')
        $l.HasReleases | Should -BeFalse
        $l.Releases.Count | Should -Be 0
    }

    It 'marca los incompletos y los -dirty' {
        $l = ConvertFrom-ReleaseListOutput -Lines (New-Probe -Rel @(
            "REL:v1.0.2+ccc3333`t2026-12-22T10:00:00Z`thistory`t10`t1.0.2`tok"
            "REL:v1.0.1+bbb2222-dirty`t2026-12-21T10:00:00Z`tmtime`t10`t1.0.1`tok"
            "REL:v1.0.0+aaa1111`t2026-12-20T10:00:00Z`tmtime`t10`t`tfalta index.html"
        ))
        ($l.Releases | Where-Object Release -eq 'v1.0.1+bbb2222-dirty').Dirty | Should -BeTrue
        ($l.Releases | Where-Object Release -eq 'v1.0.0+aaa1111').Problem | Should -Be 'falta index.html'
        ($l.Releases | Where-Object Release -eq 'v1.0.1+bbb2222-dirty').DeployedSource | Should -Be 'mtime'
    }

    It 'distingue current que no es symlink y la falta de current' {
        (ConvertFrom-ReleaseListOutput -Lines (New-Probe -Current 'notlink')).CurrentState | Should -Be 'notlink'
        (ConvertFrom-ReleaseListOutput -Lines (New-Probe -Current 'none')).CurrentState | Should -Be 'none'
    }
}

Describe 'Resolve-RollbackTarget' {
    It "'previous' resuelve al release del historial" {
        $l = ConvertFrom-ReleaseListOutput -Lines (New-Probe)
        (Resolve-RollbackTarget -List $l -RollbackTo 'previous').Target | Should -Be 'v1.0.1+bbb2222'
    }

    It "'previous' sin historial es un error que pide el nombre" {
        $l = ConvertFrom-ReleaseListOutput -Lines (New-Probe -Previous '' -History 0)
        $r = Resolve-RollbackTarget -List $l -RollbackTo 'previous'
        $r.Target | Should -Be ''
        $r.Error | Should -Match 'por su nombre'
    }

    It 'acepta el nombre exacto' {
        $l = ConvertFrom-ReleaseListOutput -Lines (New-Probe)
        (Resolve-RollbackTarget -List $l -RollbackTo 'v1.0.0+aaa1111').Target | Should -Be 'v1.0.0+aaa1111'
    }

    It 'no acepta abreviaturas ni otra capitalización' {
        $l = ConvertFrom-ReleaseListOutput -Lines (New-Probe)
        (Resolve-RollbackTarget -List $l -RollbackTo 'aaa1111').Error | Should -Match 'no existe'
        (Resolve-RollbackTarget -List $l -RollbackTo 'V1.0.0+AAA1111').Error | Should -Match 'no existe'
    }
}

Describe 'Get-ReleaseListLines' {
    BeforeAll {
        function Text($lines) { ($lines | ForEach-Object Text) -join "`n" }
    }

    It 'marca current y previous en la tabla y los nombra debajo' {
        $t = Text (Get-ReleaseListLines -List (ConvertFrom-ReleaseListOutput -Lines (New-Probe)) `
            -Cmdlet 'Publish-StaticWeb' -Name 'web' -Server 'srv-deploy' -EnvFile '.env.production')
        $t | Should -Match 'v1\.0\.2\+ccc3333 .*← current'
        $t | Should -Match 'v1\.0\.1\+bbb2222 .*← previous'
        $t | Should -Match 'previous: v1\.0\.1\+bbb2222'
    }

    It 'da los comandos de rollback con el mismo -EnvFile' {
        $t = Text (Get-ReleaseListLines -List (ConvertFrom-ReleaseListOutput -Lines (New-Probe)) `
            -Cmdlet 'Publish-StaticWeb' -Name 'web' -Server 'srv-deploy' -EnvFile '.env.production')
        $t | Should -Match ([regex]::Escape('Publish-StaticWeb -EnvFile .env.production -RollbackTo previous -Plan'))
        $t | Should -Match ([regex]::Escape('Publish-StaticWeb -EnvFile .env.production -RollbackTo <release> -Plan'))
    }

    It 'sin historial dice que previous no está definido y no ofrece -RollbackTo previous' {
        $t = Text (Get-ReleaseListLines -List (ConvertFrom-ReleaseListOutput -Lines (New-Probe -Previous '' -History 0)) `
            -Cmdlet 'Publish-StaticWeb' -Name 'web' -Server 'srv-deploy' -EnvFile '.env')
        $t | Should -Match 'previous: sin historial todavía'
        $t | Should -Not -Match 'RollbackTo previous'
        $t | Should -Match ([regex]::Escape('-RollbackTo <release> -Plan'))
    }

    It 'aclara las fechas tomadas de la carpeta' {
        $t = Text (Get-ReleaseListLines -List (ConvertFrom-ReleaseListOutput -Lines (New-Probe -Rel @(
            "REL:v1.0.2+ccc3333`t2026-12-22T10:00:00Z`tmtime`t10`t1.0.2`tok"))) `
            -Cmdlet 'Publish-StaticWeb' -Name 'web' -Server 'srv-deploy' -EnvFile '.env')
        $t | Should -Match '\* fecha de la carpeta'
    }

    It 'sin releases lo dice' {
        $t = Text (Get-ReleaseListLines -List (ConvertFrom-ReleaseListOutput -Lines @('APPDIR:/var/www/web', 'RELEASES:none')) `
            -Cmdlet 'Publish-StaticWeb' -Name 'web' -Server 'srv-deploy' -EnvFile '.env')
        $t | Should -Match 'No hay releases'
    }
}

Describe 'ConvertTo-RollbackPlan' {
    BeforeAll {
        function Plan($probe, $to) {
            ConvertTo-RollbackPlan -List (ConvertFrom-ReleaseListOutput -Lines $probe) -RollbackTo $to `
                -Cmdlet 'Publish-StaticWeb' -Server 'srv-deploy' -IP '192.0.2.10' -Actions @('Verificar')
        }
    }

    It 'previous: de current al release anterior, sin bloqueantes' {
        $p = Plan (New-Probe) 'previous'
        $p.From | Should -Be 'v1.0.2+ccc3333'
        $p.RollbackTarget | Should -Be 'v1.0.1+bbb2222'
        $p.NoOp | Should -BeFalse
        @(Get-DeployPlanBlocker -Plan $p).Count | Should -Be 0
        $p.Actions | Should -Contain 'Verificar'
        ($p.Actions -join ' ') | Should -Match 'volver a v1\.0\.2\+ccc3333'
    }

    It 'el release activo como destino no hace nada' {
        $p = Plan (New-Probe) 'v1.0.2+ccc3333'
        $p.NoOp | Should -BeTrue
        @(Get-DeployPlanBlocker -Plan $p).Count | Should -Be 0
        $p.Actions.Count | Should -Be 0
    }

    It 'un destino incompleto bloquea' {
        $p = Plan (New-Probe -Rel @(
            "REL:v1.0.2+ccc3333`t2026-12-22T10:00:00Z`thistory`t10`t1.0.2`tok"
            "REL:v1.0.1+bbb2222`t2026-12-21T10:00:00Z`thistory`t10`t`tfalta index.html")) 'previous'
        @(Get-DeployPlanBlocker -Plan $p).Count | Should -Be 1
    }

    It 'un destino -dirty avisa pero no bloquea' {
        $p = Plan (New-Probe -Previous 'v1.0.1+bbb2222-dirty' -Rel @(
            "REL:v1.0.2+ccc3333`t2026-12-22T10:00:00Z`thistory`t10`t1.0.2`tok"
            "REL:v1.0.1+bbb2222-dirty`t2026-12-21T10:00:00Z`thistory`t10`t1.0.1`tok")) 'previous'
        @(Get-DeployPlanBlocker -Plan $p).Count | Should -Be 0
        $p.Sections['Cambio']['Dirty'].Level | Should -Be 'warn'
    }

    It 'un release que no existe bloquea' {
        @(Get-DeployPlanBlocker -Plan (Plan (New-Probe) 'v9.9.9+fff0000')).Count | Should -Be 1
    }

    It 'previous sin historial bloquea' {
        @(Get-DeployPlanBlocker -Plan (Plan (New-Probe -Previous '' -History 0) 'previous')).Count | Should -Be 1
    }

    It 'current que no es symlink bloquea' {
        @(Get-DeployPlanBlocker -Plan (Plan (New-Probe -Current 'notlink') 'v1.0.0+aaa1111')).Count | Should -Be 1
    }

    It 'un servidor que no responde bloquea' {
        @(Get-DeployPlanBlocker -Plan (Plan @('ssh: Connection refused') 'previous')).Count | Should -Be 1
    }
}

Describe 'Get-MacssActor' {
    It 'devuelve usuario@equipo sin caracteres que rompan el script' {
        $a = Get-MacssActor
        $a | Should -Match '^[A-Za-z0-9._@-]+$'
        $a | Should -Match '@'
    }
}

Describe 'Get-ReleaseScript' {
    It 'antepone Release-Lib.sh y reemplaza los placeholders' {
        $s = Get-ReleaseScript -ScriptName 'Switch-StaticWebRelease.sh' -Placeholders @{
            '__NAME__' = 'web'; '__WEB_ROOT__' = '/var/www'; '__MANIFEST__' = 'macss-release.json'
            '__TARGET__' = 'v1'; '__EXPECTED_CURRENT__' = 'v2'; '__ACTION__' = 'rollback'; '__ACTOR__' = 'a@b'
        }
        $s.IndexOf('macss_lock()') | Should -BeLessThan $s.IndexOf('macss_lock "$APP_DIR"')
        $s | Should -Not -Match '__[A-Z_]+__'
    }
}
