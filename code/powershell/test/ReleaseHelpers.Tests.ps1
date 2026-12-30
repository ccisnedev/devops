# ReleaseHelpers.Tests.ps1
# -ShowReleases y -RollbackTo (ADR 0026): lectura del sondeo, resolución de 'previous', el
# listado con su ayuda, el plan del rollback y el flujo común (Invoke-ReleaseCommand) con el
# servidor simulado. El cambio real de 'current', el bloqueo y la vuelta automática se prueban en
# PublishStaticWebRollback.container.test.ps1 y PublishNodeApiRollback.container.test.ps1.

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

    It 'guarda las líneas DETAIL en el release al que pertenecen' {
        $l = ConvertFrom-ReleaseListOutput -Lines ((New-Probe) + @(
            "DETAIL:v1.0.2+ccc3333`tport`t3000"
            "DETAIL:v1.0.2+ccc3333`tenvkeys`t"
            "DETAIL:v1.0.1+bbb2222`tenv`tshared"
        ))
        $r2 = $l.Releases | Where-Object Release -eq 'v1.0.2+ccc3333'
        $r2.Details['port'] | Should -Be '3000'
        $r2.Details.ContainsKey('envkeys') | Should -BeTrue
        $r2.Details['envkeys'] | Should -Be ''
        ($l.Releases | Where-Object Release -eq 'v1.0.1+bbb2222').Details['env'] | Should -Be 'shared'
        ($l.Releases | Where-Object Release -eq 'v1.0.0+aaa1111').Details.Count | Should -Be 0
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

    It 'cita el -EnvFile como un argumento de PowerShell válido si tiene espacios o comillas (F6)' {
        $t = Text (Get-ReleaseListLines -List (ConvertFrom-ReleaseListOutput -Lines (New-Probe)) `
            -Cmdlet 'Publish-StaticWeb' -Name 'web' -Server 'srv-deploy' -EnvFile ".env blue")
        $t | Should -Match ([regex]::Escape("Publish-StaticWeb -EnvFile '.env blue' -RollbackTo previous -Plan"))
        $t | Should -Match ([regex]::Escape("Publish-StaticWeb -EnvFile '.env blue' -RollbackTo <release> -Plan"))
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

    It 'la fecha que declara el propio release no lleva la marca de la carpeta' {
        $t = Text (Get-ReleaseListLines -List (ConvertFrom-ReleaseListOutput -Lines (New-Probe -Rel @(
            "REL:v1.0.2+ccc3333`t2026-12-22T10:00:00Z`trelease`t10`t1.0.2`tok"))) `
            -Cmdlet 'Publish-NodeApi' -Name 'api' -Server 'srv-deploy' -EnvFile '.env')
        $t | Should -Not -Match '\* fecha de la carpeta'
        $t | Should -Not -Match '\d{2}:\d{2}\*'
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

Describe 'Format-PowerShellArgument' {
    It 'deja tal cual un valor que PowerShell lee como una sola palabra' {
        Format-PowerShellArgument '.env.production' | Should -Be '.env.production'
        Format-PowerShellArgument 'C:\deploy\.env' | Should -Be 'C:\deploy\.env'
        Format-PowerShellArgument 'config/.env.uat' | Should -Be 'config/.env.uat'
    }

    It 'entre comillas simples, con la comilla doblada, todo lo demás' {
        Format-PowerShellArgument '.env blue' | Should -Be "'.env blue'"
        Format-PowerShellArgument "it's.env" | Should -Be "'it''s.env'"
        Format-PowerShellArgument '$HOME/.env' | Should -Be "'`$HOME/.env'"
        Format-PowerShellArgument '.env;rm' | Should -Be "'.env;rm'"
        Format-PowerShellArgument '-x.env' | Should -Be "'-x.env'"
        Format-PowerShellArgument '' | Should -Be "''"
    }

    It 'lo que devuelve, pegado en PowerShell, es el mismo valor' {
        foreach ($v in '.env blue', "it's.env", '$HOME/.env', '.env;rm', '-x.env', 'a`b', 'a"b', '.env (2)') {
            $text = Format-PowerShellArgument $v
            $tokens = $null; $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput("Write-Output $text", [ref]$tokens, [ref]$errors)
            $errors.Count | Should -Be 0
            $ast.EndBlock.Statements[0].PipelineElements[0].CommandElements.Count | Should -Be 2
            $ast.EndBlock.Statements[0].PipelineElements[0].CommandElements[1].SafeGetValue() | Should -BeExactly $v
        }
    }
}

Describe 'Format-BashArgument' {
    It 'deja tal cual una palabra que bash no expande ni parte' {
        Format-BashArgument '/opt/app/api/releases/v1.0.2+ccc3333' | Should -BeExactly '/opt/app/api/releases/v1.0.2+ccc3333'
        Format-BashArgument 'ecosystem.config.json' | Should -BeExactly 'ecosystem.config.json'
        Format-BashArgument 'api-v2_x:1,2@3%' | Should -BeExactly 'api-v2_x:1,2@3%'
    }

    It "entre comillas simples todo lo demás; la comilla simple, como '\''" {
        Format-BashArgument '/opt/app/api/releases/v1.0.2 blue' | Should -BeExactly "'/opt/app/api/releases/v1.0.2 blue'"
        Format-BashArgument "/opt/app/api/releases/v1.0.2 blue's" | Should -BeExactly "'/opt/app/api/releases/v1.0.2 blue'\''s'"
        Format-BashArgument '$HOME' | Should -BeExactly "'`$HOME'"
        Format-BashArgument 'a;b' | Should -BeExactly "'a;b'"
        Format-BashArgument '~/x' | Should -BeExactly "'~/x'"
        Format-BashArgument 'a=b' | Should -BeExactly "'a=b'"
        Format-BashArgument 'a*' | Should -BeExactly "'a*'"
        Format-BashArgument '' | Should -BeExactly "''"
    }

    It 'con una comilla doble, $''...'' con \x22, \x27 y \x5c: nunca escribe una comilla doble (V3-F1)' {
        Format-BashArgument '/opt/app/api/releases/v1 "blue"' | Should -BeExactly "`$'/opt/app/api/releases/v1 \x22blue\x22'"
        Format-BashArgument "a`"b's\c" | Should -BeExactly "`$'a\x22b\x27s\x5cc'"
        Format-BashArgument 'a"$HOME;`x' | Should -BeExactly "`$'a\x22`$HOME;``x'"
        Format-BashArgument '"cafe' | Should -BeExactly "`$'\x22cafe'"
    }
}

Describe 'Format-SshCommand' {
    It 'ningún valor deja una comilla doble en el comando: PowerShell 5.1 no la escapa al pasársela a ssh (V3-F1)' {
        foreach ($v in 'v1 blue', "v1 blue's", 'v1$HOME', 'v1"q', 'v1`b', 'v1;rm', "v1 `"a`" b's `$x ``y; z") {
            $cmd = "ln -sfn $(Format-BashArgument "/opt/app/api/releases/$v") /opt/app/api/current.tmp"
            $text = Format-SshCommand -Server 'srv-deploy' -Command $cmd
            $text | Should -Not -Match '"'
            $tokens = $null; $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
            $errors.Count | Should -Be 0
            @($ast.EndBlock.Statements[0].PipelineElements[0].CommandElements | ForEach-Object { $_.SafeGetValue() }) |
                Should -Be @('ssh', 'srv-deploy', $cmd)
        }
    }

    It 'el comando remoto va como un solo argumento de PowerShell, sin comillas dobles' {
        $cmd = "ln -sfn '/opt/app/api/releases/v1.0.2 blue'\''s' /opt/app/api/current.tmp"
        $text = Format-SshCommand -Server 'srv-deploy' -Command $cmd
        $text | Should -BeExactly ("ssh srv-deploy '" + $cmd.Replace("'", "''") + "'")
        $text | Should -Not -Match '"'
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $els = $ast.EndBlock.Statements[0].PipelineElements[0].CommandElements
        @($els | ForEach-Object { $_.SafeGetValue() }) | Should -Be @('ssh', 'srv-deploy', $cmd)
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
    It 'antepone Release-Lib.sh y el chequeo del tipo de app, y reemplaza los placeholders en todas las partes' {
        $s = Get-ReleaseScript -ScriptName 'Switch-Release.sh' -Kind 'StaticWeb' -Placeholders @{
            '__APP_DIR__' = '/var/www/web'; '__MANIFEST__' = 'macss-release.json'
            '__TARGET__' = 'v1'; '__EXPECTED_CURRENT__' = 'v2'; '__ACTION__' = 'rollback'; '__ACTOR__' = 'a@b'
        }
        $s.IndexOf('macss_lock()') | Should -BeLessThan $s.IndexOf('macss_release_check()')
        $s.IndexOf('macss_release_check()') | Should -BeLessThan $s.IndexOf('macss_lock "$APP_DIR"')
        $s | Should -Match 'MACSS_MANIFEST="macss-release.json"'
        $s | Should -Match 'APP_DIR="/var/www/web"'
        # __USE_SUDO__ es opcional: el script lo neutraliza si no se reemplaza.
        ($s -replace 'case "\$USE_SUDO" in __\*__\)', '') | Should -Not -Match '__(?!USE_SUDO__)[A-Z_]+__'
    }

    It 'el chequeo de Node exige RELEASE y el entrypoint' {
        $s = Get-ReleaseScript -ScriptName 'List-Releases.sh' -Kind 'NodeApi' -Placeholders @{
            '__APP_DIR__' = '/opt/app/api'; '__ENTRYPOINT__' = 'dist/main.js'
        }
        $s | Should -Match 'MACSS_ENTRYPOINT="dist/main.js"'
        $s | Should -Match 'grep -qxF "release=\$r" "\$d/RELEASE"'
        $s | Should -Match 'macss_release_details\(\)'
        # __EXPECTED_PORT__, __ECOSYSTEM_CWD__ y __ECOSYSTEM_ROLLBACK_TO__ solo los trae un rollback, y
        # __USAGE__/__UNIT__ el sondeo de la retención (ADR 0033): el script los neutraliza si no se
        # reemplazan.
        ($s -replace 'case "\$MACSS_(EXPECTED_PORT|ECOSYSTEM_CWD|ECOSYSTEM_ROLLBACK_TO|USAGE|UNIT)" in __\*__\)', '') |
            Should -Not -Match '__(?!(EXPECTED_PORT|ECOSYSTEM_CWD|ECOSYSTEM_ROLLBACK_TO|USAGE|UNIT)__)[A-Z_]+__'
    }

    It 'en el cambio de un rollback, el chequeo de Node exige el PORT que vio el plan (F2)' {
        $s = Get-ReleaseScript -ScriptName 'Switch-Release.sh' -Kind 'NodeApi' -Placeholders @{
            '__APP_DIR__' = '/opt/app/api'; '__ENTRYPOINT__' = 'dist/main.js'; '__EXPECTED_PORT__' = '3100'
            '__TARGET__' = 'v1'; '__EXPECTED_CURRENT__' = 'v2'; '__ACTION__' = 'rollback'; '__ACTOR__' = 'a@b'
        }
        $s | Should -Match 'MACSS_EXPECTED_PORT="3100"'
        $s.IndexOf('macss_release_check()') | Should -BeLessThan $s.IndexOf('macss_release_check "$TARGET_DIR"')
    }

    It "Switch-Release.sh dice qué es 'current' en toda salida con error: el trap va antes del bloqueo (V3-F2)" {
        $s = Get-ReleaseScript -ScriptName 'Switch-Release.sh' -Kind 'StaticWeb' -Placeholders @{
            '__APP_DIR__' = '/var/www/web'; '__MANIFEST__' = 'macss-release.json'
            '__TARGET__' = 'v1'; '__EXPECTED_CURRENT__' = 'v2'; '__ACTION__' = 'rollback'; '__ACTOR__' = 'a@b'
        }
        $s | Should -Match 'macss_current_state\(\)'
        $trap = [regex]::Match($s, '(?m)^trap .*CURRENT:\$\(macss_current_state "\$APP_DIR"\).* EXIT$')
        $trap.Success | Should -BeTrue
        $trap.Index | Should -BeLessThan $s.IndexOf('macss_lock "$APP_DIR"')
    }

    It 'sin -Kind no antepone ningún chequeo (scripts de instalación)' {
        $s = Get-ReleaseScript -ScriptName 'Install-NodeApi.sh' -Placeholders @{ '__NAME__' = 'api' }
        $s | Should -Match 'macss_lock\(\)'
        $s | Should -Not -Match 'macss_release_check'
    }
}

Describe 'Invoke-ReleaseCommand' {
    # El flujo común con el servidor simulado: el sondeo devuelve un listado fijo y cada
    # Switch-Release.sh devuelve el código que el caso necesita. Lo que importa es el orden de las
    # operaciones y lo que se le dice a quien ejecuta cuando algo falla.
    BeforeAll {
        function Get-MacssActor { 'test@equipo' }
        function Confirm-MacssChange { $true }
        function Save-DeployPlan { 'plan.md' }
        function Show-DeployPlan { }
        function Invoke-RemoteScriptCapture { param($ScriptContent) $script:probe }
        function Invoke-RemoteScript {
            [CmdletBinding()]
            param($ScriptContent, $User, $IP, $Port, $KeyPath, $ScriptPrefix)
            $action = if ($ScriptContent -match 'ACTION="(\w+)"') { $Matches[1] } else { '?' }
            $to = if ($ScriptContent -match 'TARGET="([^"]+)"') { $Matches[1] } else { '?' }
            $script:calls.Add("switch:${action}:$to")
            $script:switchScripts.Add($ScriptContent)
            # Lo que el servidor imprime, como Invoke-RemoteScript: con Write-Host. switchSays sale
            # en cada cambio; switchSaysPerCall, una lista por cambio, en orden.
            foreach ($l in $script:switchSays) { Write-Host $l }
            if ($script:switchSaysPerCall.Count -gt 0) {
                foreach ($l in @($script:switchSaysPerCall[0])) { Write-Host $l }
                $script:switchSaysPerCall = @($script:switchSaysPerCall | Select-Object -Skip 1)
            }
            $code = $script:switchCodes[0]
            $script:switchCodes = @($script:switchCodes | Select-Object -Skip 1)
            return $code
        }

        function New-RollbackParams {
            param([scriptblock]$AfterSwitch, [scriptblock]$AfterRevert, [scriptblock]$ManualRestart,
                [scriptblock]$PlanDetails, [string]$To = 'previous', [string]$EnvFile = '.env', [string]$Mode = 'RollbackApply')
            $p = @{
                Mode = $Mode; Cmdlet = 'Publish-NodeApi'; Name = 'api'; Server = 'srv-deploy'
                Ssh = [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' }
                AppDir = '/opt/app/api'; Kind = 'NodeApi'; EnvFile = $EnvFile; ProjectRoot = $TestDrive
                RollbackTo = $To; Context = @{ Tag = 'ctx' }
                CheckPlaceholders = @{ '__ENTRYPOINT__' = 'server.js' }
                AfterSwitch = $AfterSwitch
            }
            if ($Mode -eq 'RollbackApply') { $p.AutoApprove = $true }
            if ($AfterRevert) { $p.AfterRevert = $AfterRevert }
            if ($ManualRestart) { $p.ManualRestart = $ManualRestart }
            if ($PlanDetails) { $p.PlanDetails = $PlanDetails }
            return $p
        }
        function Invoke-Rollback {
            param([scriptblock]$AfterSwitch, [scriptblock]$AfterRevert, [scriptblock]$ManualRestart,
                [scriptblock]$PlanDetails, [string]$To = 'previous')
            $p = New-RollbackParams -AfterSwitch $AfterSwitch -AfterRevert $AfterRevert -ManualRestart $ManualRestart `
                -PlanDetails $PlanDetails -To $To
            Invoke-ReleaseCommand @p 6>$null
        }
    }

    BeforeEach {
        $script:probe = New-Probe
        $script:calls = [System.Collections.Generic.List[string]]::new()
        $script:switchCodes = @(0, 0)
        $script:switchSays = @()
        $script:switchSaysPerCall = @()
        $script:switchScripts = [System.Collections.Generic.List[string]]::new()
    }

    It 'si verifica, mueve current una vez y devuelve From/To' {
        $r = Invoke-Rollback -AfterSwitch { param($Release, $Info, $Ctx) $script:calls.Add("verify:${Release}:$($Ctx.Tag)"); [pscustomobject]@{ Level = 'ok'; Text = 'bien' } }
        $r.Changed | Should -BeTrue
        $r.From | Should -Be 'v1.0.2+ccc3333'
        $r.To | Should -Be 'v1.0.1+bbb2222'
        $script:calls | Should -Be @('switch:rollback:v1.0.1+bbb2222', 'verify:v1.0.1+bbb2222:ctx')
    }

    It 'si no verifica, vuelve, corre AfterRevert sobre el release de origen y lo dice' {
        $err = $null
        try {
            Invoke-Rollback -AfterSwitch { param($Release) $script:calls.Add("verify:$Release"); [pscustomobject]@{ Level = 'error'; Text = 'proceso en otro release' } } `
                -AfterRevert { param($Release) $script:calls.Add("restore:$Release"); [pscustomobject]@{ Level = 'ok'; Text = 'bien' } }
        } catch { $err = $_.Exception.Message }
        $script:calls | Should -Be @('switch:rollback:v1.0.1+bbb2222', 'verify:v1.0.1+bbb2222', 'switch:revert:v1.0.2+ccc3333', 'restore:v1.0.2+ccc3333')
        $err | Should -Match 'proceso en otro release'
        $err | Should -Match 'Se volvió a v1\.0\.2\+ccc3333.*reiniciado y verificado'
    }

    It 'una excepción en AfterSwitch cuenta como fallo y también vuelve' {
        $err = $null
        try { Invoke-Rollback -AfterSwitch { throw 'scp cortado' } } catch { $err = $_.Exception.Message }
        $script:calls | Should -Contain 'switch:revert:v1.0.2+ccc3333'
        $err | Should -Match 'scp cortado'
    }

    It 'si tampoco verifica la vuelta, dice en qué estado quedó y da los comandos manuales del symlink y del reinicio (F5)' {
        $err = $null
        try {
            Invoke-Rollback -AfterSwitch { [pscustomobject]@{ Level = 'error'; Text = 'healthcheck' } } `
                -AfterRevert { [pscustomobject]@{ Level = 'error'; Text = 'tampoco arranca' } } `
                -ManualRestart { param($Release) "reiniciar $Release" }
        } catch { $err = $_.Exception.Message }
        $err | Should -Match "'current' volvió a v1\.0\.2\+ccc3333"
        $err | Should -Match 'tampoco arranca'
        $err | Should -Match ([regex]::Escape("ssh srv-deploy 'ln -sfn /opt/app/api/releases/v1.0.2+ccc3333 /opt/app/api/current.tmp && mv -T /opt/app/api/current.tmp /opt/app/api/current'"))
        $err | Should -Match 'reiniciar v1\.0\.2\+ccc3333'
    }

    It 'el comando manual del symlink se puede pegar aunque el release tenga un espacio o una comilla (V2-F5, V3-F1)' {
        foreach ($from in "v1.0.2 blue's", 'v1.0.2 blue', 'v1.0.2 "blue"', "v1 `"a`" b's `$x ``y; z") {
            $script:probe = New-Probe -Current $from -Rel @(
                "REL:v1.0.1+bbb2222`t2026-12-21T10:00:00Z`thistory`t2048`t1.0.1`tok"
                "REL:$from`t2026-12-22T10:00:00Z`thistory`t2048`t1.0.2`tok"
            )
            $script:switchCodes = @(0, 0)
            $err = $null
            try {
                Invoke-Rollback -AfterSwitch { [pscustomobject]@{ Level = 'error'; Text = 'healthcheck' } } `
                    -AfterRevert { [pscustomobject]@{ Level = 'error'; Text = 'tampoco arranca' } }
            } catch { $err = $_.Exception.Message }
            $m = [regex]::Match($err, 'a mano: (ssh .*)$')
            $m.Success | Should -BeTrue
            $m.Groups[1].Value | Should -Not -Match '"'
            $tokens = $null; $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($m.Groups[1].Value, [ref]$tokens, [ref]$errors)
            $errors.Count | Should -Be 0
            $ast.EndBlock.Statements.Count | Should -Be 1
            $els = @($ast.EndBlock.Statements[0].PipelineElements[0].CommandElements | ForEach-Object { $_.SafeGetValue() })
            $els.Count | Should -Be 3
            $els[0..1] | Should -Be @('ssh', 'srv-deploy')
            $els[2] | Should -BeExactly ("ln -sfn $(Format-BashArgument "/opt/app/api/releases/$from") /opt/app/api/current.tmp && " +
                'mv -T /opt/app/api/current.tmp /opt/app/api/current')
        }
    }

    It 'si falla el cambio de vuelta, da el comando manual del symlink y del reinicio' {
        $script:switchCodes = @(0, 1)
        $err = $null
        try {
            Invoke-Rollback -AfterSwitch { [pscustomobject]@{ Level = 'error'; Text = 'healthcheck' } } `
                -AfterRevert { $script:calls.Add('restore') ; [pscustomobject]@{ Level = 'ok'; Text = '' } } `
                -ManualRestart { param($Release) "reiniciar $Release" }
        } catch { $err = $_.Exception.Message }
        $script:calls | Should -Not -Contain 'restore'
        $err | Should -Match "'current' puede estar en v1\.0\.1\+bbb2222"
        $err | Should -Match ([regex]::Escape('ln -sfn /opt/app/api/releases/v1.0.2+ccc3333 /opt/app/api/current.tmp'))
        $err | Should -Match 'y después: reiniciar v1\.0\.2\+ccc3333'
    }

    It "si otra operación mueve 'current' antes de la vuelta, el error dice a qué apunta según el servidor (V2-F7)" {
        $script:switchCodes = @(0, 3)
        $script:switchSaysPerCall = @(
            , @()
            , @("ERROR: 'current' cambió desde el plan: ahora es v1.0.0+aaa1111 (el plan vio v1.0.1+bbb2222). Repita -Plan.", 'CURRENT:v1.0.0+aaa1111')
        )
        $err = $null
        try {
            Invoke-Rollback -AfterSwitch { [pscustomobject]@{ Level = 'error'; Text = 'healthcheck' } } `
                -AfterRevert { $script:calls.Add('restore'); [pscustomobject]@{ Level = 'ok'; Text = '' } } `
                -ManualRestart { param($Release) "reiniciar $Release" }
        } catch { $err = $_.Exception.Message }
        $script:calls | Should -Not -Contain 'restore'
        $err | Should -Match 'la vuelta a v1\.0\.2\+ccc3333 también falló'
        $err | Should -Match 'otra operación'
        $err | Should -Match "'current' apunta a v1\.0\.0\+aaa1111, según el servidor"
        $err | Should -Not -Match 'puede estar en v1\.0\.1\+bbb2222'
        $err | Should -Match ([regex]::Escape('ln -sfn /opt/app/api/releases/v1.0.2+ccc3333 /opt/app/api/current.tmp'))
        $err | Should -Match 'y después: reiniciar v1\.0\.2\+ccc3333'
    }

    It "si 'current' dejó de ser un symlink antes de la vuelta, el error lo dice (V2-F7)" {
        $script:switchCodes = @(0, 1)
        $script:switchSaysPerCall = @(@(), @('CURRENT:notlink'))
        $err = $null
        try { Invoke-Rollback -AfterSwitch { [pscustomobject]@{ Level = 'error'; Text = 'healthcheck' } } } catch { $err = $_.Exception.Message }
        $err | Should -Match "'current' ya no es un symlink, según el servidor"
        $err | Should -Not -Match 'puede estar en v1\.0\.1\+bbb2222'
    }

    It "si la vuelta falla con 4 o 75, el error dice a qué apunta 'current' según el servidor, no que 'puede estar' (V3-F2)" {
        foreach ($code in 4, 75) {
            $script:switchCodes = @(0, $code)
            $script:switchSaysPerCall = @(@(), @('ERROR: algo', 'CURRENT:v1.0.1+bbb2222'))
            $err = $null
            try { Invoke-Rollback -AfterSwitch { [pscustomobject]@{ Level = 'error'; Text = 'healthcheck' } } } catch { $err = $_.Exception.Message }
            $err | Should -Match "también falló \(código $code"
            $err | Should -Match "'current' apunta a v1\.0\.1\+bbb2222, según el servidor"
            $err | Should -Not -Match 'puede estar'
        }
    }

    It "un 'current' que no existe, o que el servidor no pudo leer, también se dice: al ir y al volver (V3-F2)" {
        $cases = @(
            @{ Says = 'CURRENT:none'; Want = "'current' no existe, según el servidor" }
            @{ Says = 'CURRENT:unreadable'; Want = "El servidor no pudo leer a qué apunta 'current'" }
        )
        foreach ($c in $cases) {
            $script:switchCodes = @(1)
            $script:switchSays = @($c.Says)
            $script:switchSaysPerCall = @()
            $err = $null
            try { Invoke-Rollback -AfterSwitch { [pscustomobject]@{ Level = 'ok'; Text = '' } } } catch { $err = $_.Exception.Message }
            $err | Should -Match ([regex]::Escape($c.Want))
            $err | Should -Not -Match 'sigue siendo'

            $script:switchCodes = @(0, 1)
            $script:switchSays = @()
            $script:switchSaysPerCall = @(@(), @($c.Says))
            $err = $null
            try { Invoke-Rollback -AfterSwitch { [pscustomobject]@{ Level = 'error'; Text = 'healthcheck' } } } catch { $err = $_.Exception.Message }
            $err | Should -Match ([regex]::Escape($c.Want))
            $err | Should -Not -Match 'puede estar'
        }
    }

    It 'con el bloqueo tomado no verifica ni vuelve' {
        $script:switchCodes = @(75)
        $err = $null
        try { Invoke-Rollback -AfterSwitch { $script:calls.Add('verify'); [pscustomobject]@{ Level = 'ok'; Text = '' } } } catch { $err = $_.Exception.Message }
        $script:calls | Should -Be @('switch:rollback:v1.0.1+bbb2222')
        $err | Should -Match 'otra operación'
    }

    It 'el release activo como destino no toca el servidor' {
        $r = Invoke-Rollback -To 'v1.0.2+ccc3333' -AfterSwitch { $script:calls.Add('verify') }
        $r.Changed | Should -BeFalse
        $script:calls.Count | Should -Be 0
    }

    It "si 'current' cambió desde el plan, dice a qué apunta ahora según el servidor, no lo que vio el plan (F7)" {
        $script:switchCodes = @(3)
        $script:switchSays = @(
            "ERROR: 'current' cambió desde el plan: ahora es v1.0.0+aaa1111 (el plan vio v1.0.2+ccc3333). Repita -Plan."
            'CURRENT:v1.0.0+aaa1111'
        )
        $err = $null
        try { Invoke-Rollback -AfterSwitch { $script:calls.Add('verify'); [pscustomobject]@{ Level = 'ok'; Text = '' } } } catch { $err = $_.Exception.Message }
        $script:calls | Should -Be @('switch:rollback:v1.0.1+bbb2222')
        $err | Should -Match "cambió desde el plan"
        $err | Should -Match "'current' apunta a v1\.0\.0\+aaa1111"
        $err | Should -Not -Match 'sigue siendo v1\.0\.2\+ccc3333'
    }

    It "si 'current' dejó de ser un symlink desde el plan, lo dice (F7)" {
        $script:switchCodes = @(1)
        $script:switchSays = @('CURRENT:notlink')
        $err = $null
        try { Invoke-Rollback -AfterSwitch { [pscustomobject]@{ Level = 'ok'; Text = '' } } } catch { $err = $_.Exception.Message }
        $err | Should -Match "'current' ya no es un symlink"
        $err | Should -Not -Match 'sigue siendo v1\.0\.2\+ccc3333'
    }

    It 'lo que PlanDetails fija para el cambio va al Switch-Release.sh del rollback, no al de la vuelta (F2)' {
        $details = { param($List, $Target) @{ Notes = @{}; Actions = @(); SwitchPlaceholders = @{ '__EXPECTED_PORT__' = '3100' } } }
        try {
            Invoke-Rollback -PlanDetails $details -AfterSwitch { [pscustomobject]@{ Level = 'error'; Text = 'healthcheck' } } `
                -AfterRevert { [pscustomobject]@{ Level = 'ok'; Text = 'bien' } }
        } catch { }
        $script:calls | Should -Be @('switch:rollback:v1.0.1+bbb2222', 'switch:revert:v1.0.2+ccc3333')
        $script:switchScripts[0] | Should -Match 'MACSS_EXPECTED_PORT="3100"'
        $script:switchScripts[1] | Should -Not -Match 'MACSS_EXPECTED_PORT="3100"'
    }

    It 'los comandos que sugiere el plan y el final citan el -EnvFile (F6)' {
        $p = New-RollbackParams -Mode 'RollbackPlan' -EnvFile '.env blue' -AfterSwitch { }
        $out = (Invoke-ReleaseCommand @p 6>&1 | Out-String)
        $out | Should -Match ([regex]::Escape("Publish-NodeApi -EnvFile '.env blue' -RollbackTo previous -Apply"))

        $p = New-RollbackParams -EnvFile '.env blue' -AfterSwitch { [pscustomobject]@{ Level = 'ok'; Text = 'bien' } }
        $out = (Invoke-ReleaseCommand @p 6>&1 | Out-String)
        $out | Should -Match ([regex]::Escape("Para deshacerlo: Publish-NodeApi -EnvFile '.env blue' -RollbackTo previous -Plan"))
    }

    It 'PlanDetails recibe el destino solo si de verdad se va a ir a él' {
        $script:seen = @()
        $p = @{
            Mode = 'RollbackPlan'; Cmdlet = 'Publish-NodeApi'; Name = 'api'; Server = 'srv-deploy'
            Ssh = [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' }
            AppDir = '/opt/app/api'; Kind = 'NodeApi'; EnvFile = '.env'; ProjectRoot = $TestDrive
            AfterSwitch = { }; PlanDetails = { param($List, $Target) $script:seen += "[$Target]"; @{ Notes = @{}; Actions = @() } }
        }
        foreach ($to in 'previous', 'v1.0.2+ccc3333', 'v9.9.9+fff0000') { Invoke-ReleaseCommand @p -RollbackTo $to 6>$null }
        $script:seen | Should -Be @('[v1.0.1+bbb2222]', '[]', '[]')
    }
}
