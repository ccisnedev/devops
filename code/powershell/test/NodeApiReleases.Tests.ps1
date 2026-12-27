# NodeApiReleases.Tests.ps1
# Lo propio de Publish-NodeApi en -RollbackTo (ADR 0027): las filas del plan (configuración, claves
# del .env solo por nombre, puerto, lo que no vuelve), la lectura de desde qué release corren los
# procesos, y que el reinicio y el healthcheck son los mismos del despliegue. Sin servidor: el
# rollback real con pm2 se prueba en PublishNodeApiRollback.container.test.ps1.

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"
    . "$PSScriptRoot/../Private/DeployPlan.ps1"
    . "$PSScriptRoot/../Private/ReleaseHelpers.ps1"
    . "$PSScriptRoot/../Private/NodeApiReleases.ps1"

    $script:Cfg = [pscustomobject]@{
        Name = 'api'; Entrypoint = 'server.js'; ProcessManager = 'pm2'; UseSudo = $false
        HealthRetries = 5; HealthInterval = 2; BasePath = '/api/v1'
    }

    # Un sondeo con el release activo (r2) y el destino (r1), cada uno con sus DETAIL.
    function New-NodeList {
        param(
            [hashtable]$Current = @{ env = 'file'; envkeys = 'DB_HOST,PORT'; port = '3000'; ecosystem = 'ecosystem.config.json' },
            [hashtable]$Target = @{ env = 'file'; envkeys = 'DB_HOST,PORT'; port = '3000'; ecosystem = 'ecosystem.config.json' }
        )
        $lines = @(
            'APPDIR:/opt/app/api', 'CURRENT:v1.0.2+bbb2222', 'PREVIOUS:v1.0.1+aaa1111', 'HISTORY:2'
            "REL:v1.0.1+aaa1111`t2026-12-21T10:00:00Z`thistory`t100`t1.0.1`tok"
            "REL:v1.0.2+bbb2222`t2026-12-22T10:00:00Z`thistory`t100`t1.0.2`tok"
        )
        foreach ($k in $Current.Keys) { $lines += "DETAIL:v1.0.2+bbb2222`t$k`t$($Current[$k])" }
        foreach ($k in $Target.Keys) { $lines += "DETAIL:v1.0.1+aaa1111`t$k`t$($Target[$k])" }
        ConvertFrom-ReleaseListOutput -Lines $lines
    }
    function Rows($list, $target = 'v1.0.1+aaa1111') {
        (Get-NodeApiRollbackDetails -List $list -Target $target -Config $script:Cfg)
    }
    # Un sondeo de procesos que terminó bien: sus líneas, la marca de fin y código 0.
    function Invoke-ProcCheck([string[]]$Lines, [string]$Release, [string]$ProcessManager) {
        ConvertTo-NodeProcessCheck -Lines (@($Lines) + 'PROBE:end') -ExitCode 0 -Release $Release -ProcessManager $ProcessManager
    }
}

Describe 'Get-NodeApiRollbackDetails' {
    It 'sin destino (no habrá cambio) no agrega nada' {
        $d = Rows (New-NodeList) ''
        $d.Notes.Count | Should -Be 0
        $d.Actions.Count | Should -Be 0
    }

    It 'dice qué vuelve con el release y qué no' {
        $d = Rows (New-NodeList)
        $d.Notes['Vuelve'].Text | Should -Be 'el código del release, su .env y su ecosystem.config.json'
        $d.Notes['Base de datos'].Level | Should -Be 'warn'
        $d.Notes['Base de datos'].Text | Should -Match 'migraciones'
        $d.Notes['No vuelve'].Text | Should -Match 'shared/.*versión de Node'
    }

    It 'las mismas claves y el mismo puerto: sin avisos' {
        $d = Rows (New-NodeList)
        $d.Notes['Claves'].Level | Should -Be 'ok'
        $d.Notes['Puerto'].Level | Should -Be 'ok'
        $d.Notes['Puerto'].Text | Should -Be '3000 (el mismo)'
        @(Get-DeployPlanBlocker -Plan ([pscustomobject]@{ Sections = [ordered]@{ C = $d.Notes } })).Count | Should -Be 0
    }

    It 'lista las claves que solo tiene cada uno, por nombre' {
        $d = Rows (New-NodeList -Current @{ env = 'file'; envkeys = 'DB_HOST,PORT,REDIS_URL'; port = '3000' } `
                                -Target @{ env = 'file'; envkeys = 'DB_HOST,LEGACY_FLAG,PORT'; port = '3000' })
        $d.Notes['Solo en actual'].Text | Should -Match '^REDIS_URL '
        $d.Notes['Solo en destino'].Text | Should -Match '^LEGACY_FLAG '
        $d.Notes.Contains('Claves') | Should -BeFalse
    }

    It 'un cambio de puerto avisa que nginx sigue en el actual' {
        $d = Rows (New-NodeList -Target @{ env = 'file'; envkeys = 'PORT'; port = '3001' })
        $d.Notes['Puerto'].Level | Should -Be 'warn'
        $d.Notes['Puerto'].Text | Should -Match '3000 -> 3001: nginx sigue apuntando a 3000'
        ($d.Actions -join "`n") | Should -Match ([regex]::Escape('http://127.0.0.1:3001/api/v1/health (5 intentos cada 2s)'))
    }

    It 'fija para el cambio el PORT con el que va a verificar el destino (F2)' {
        $d = Rows (New-NodeList -Target @{ env = 'file'; envkeys = 'PORT'; port = '3001' })
        $d.SwitchPlaceholders['__EXPECTED_PORT__'] | Should -Be '3001'
    }

    It 'un destino sin PORT bloquea' {
        $d = Rows (New-NodeList -Target @{ env = 'file'; envkeys = 'DB_HOST'; port = '' })
        $d.Notes['Puerto'].Level | Should -Be 'error'
        $d.Notes['Puerto'].Text | Should -Match 'no declara PORT'
    }

    It 'un destino sin .env avisa y bloquea por el puerto' {
        $d = Rows (New-NodeList -Target @{ env = 'none' })
        $d.Notes['Config'].Level | Should -Be 'warn'
        $d.Notes['Puerto'].Level | Should -Be 'error'
        $d.Notes['Vuelve'].Text | Should -Be 'el código del release'
    }

    It 'con el .env compartido en los dos: la configuración no cambia y no se comparan claves' {
        $shared = @{ env = 'shared'; envkeys = 'DB_HOST,PORT'; port = '3050' }
        $d = Rows (New-NodeList -Current $shared -Target $shared)
        $d.Notes['Config'].Text | Should -Match 'shared/\.env.*no cambia'
        $d.Notes.Contains('Claves') | Should -BeFalse
        $d.Notes['Puerto'].Text | Should -Be '3050 (el mismo)'
        $d.Notes['Vuelve'].Text | Should -Not -Match '\.env'
    }

    It 'si uno lee shared/.env y el otro trae el suyo, lo avisa' {
        $d = Rows (New-NodeList -Current @{ env = 'shared'; envkeys = 'PORT'; port = '3000' } -Target @{ env = 'file'; envkeys = 'PORT'; port = '3000' })
        $d.Notes['Config'].Level | Should -Be 'warn'
        $d.Notes['Config'].Text | Should -Match 'el release activo lee shared/\.env'
    }

    It 'un .env del destino que enlaza fuera del release y de shared/ avisa con la ruta, no bloquea y compara claves (F4)' {
        $d = Rows (New-NodeList -Target @{ env = 'external'; envlink = '/etc/api/env'; envkeys = 'DB_HOST,LEGACY_FLAG,PORT'; port = '3000' })
        $d.Notes['Config'].Level | Should -Be 'warn'
        $d.Notes['Config'].Text | Should -Match ([regex]::Escape('/etc/api/env'))
        $d.Notes['Config'].Text | Should -Match 'fuera del release y de shared/'
        $d.Notes['Vuelve'].Text | Should -Not -Match '\.env'
        $d.Notes['Solo en destino'].Text | Should -Match '^LEGACY_FLAG '
        @(Get-DeployPlanBlocker -Plan ([pscustomobject]@{ Sections = [ordered]@{ C = $d.Notes } })).Count | Should -Be 0
    }

    It 'si los dos enlazan al mismo archivo de fuera, también avisa con la ruta, no bloquea y compara claves (V2-F4)' {
        # ADR 0027 §3: un enlace a otro sitio es un aviso, lo usen uno o los dos releases.
        $ext = @{ env = 'external'; envlink = '/etc/api/env'; envkeys = 'DB_HOST,PORT'; port = '3000' }
        $d = Rows (New-NodeList -Current $ext -Target $ext)
        $d.Notes['Config'].Level | Should -Be 'warn'
        $d.Notes['Config'].Text | Should -Match ([regex]::Escape('/etc/api/env'))
        $d.Notes['Config'].Text | Should -Match 'fuera del release y de shared/'
        $d.Notes['Config'].Text | Should -Match 'no vuelve con el rollback'
        $d.Notes['Claves'].Text | Should -Be 'las mismas en los dos releases'
        @(Get-DeployPlanBlocker -Plan ([pscustomobject]@{ Sections = [ordered]@{ C = $d.Notes } })).Count | Should -Be 0
    }

    It 'si el enlace de fuera no declara PORT, el bloqueante nombra la ruta (F4)' {
        $d = Rows (New-NodeList -Target @{ env = 'external'; envlink = '/etc/api/env'; envkeys = 'DB_HOST'; port = '' })
        $d.Notes['Puerto'].Level | Should -Be 'error'
        $d.Notes['Puerto'].Text | Should -Match ([regex]::Escape('/etc/api/env'))
    }

    It 'los pasos: reinicio por el camino del despliegue, healthcheck y procesos' {
        $d = Rows (New-NodeList)
        $d.Actions[0] | Should -Match 'pm2 delete \+ start desde current \+ save'
        $d.Actions[2] | Should -Match 'releases/v1\.0\.1\+aaa1111'
        $sys = Get-NodeApiRollbackDetails -List (New-NodeList) -Target 'v1.0.1+aaa1111' -Config ([pscustomobject]@{
            Name = 'api'; ProcessManager = 'systemd'; HealthRetries = 6; HealthInterval = 3; BasePath = '' })
        $sys.Actions[0] | Should -Match 'systemctl restart api'
    }

    It 'ningún valor del .env llega al plan: solo nombres y PORT' {
        $d = Rows (New-NodeList)
        $text = ($d.Notes.Values | ForEach-Object Text) -join ' '
        $text | Should -Not -Match '='
    }
}

Describe 'ConvertTo-NodeProcessCheck' {
    # PROC:<nombre>\t<pid>\t<release de su directorio>\t<release de su script>\t<arranque>[\t<ruta>...]
    It 'verifica si todos los procesos corren desde el release, directorio y script' {
        $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t-", "PROC:api-worker`t102`tv1`tv1`t-") -Release 'v1' -ProcessManager 'pm2'
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Match '2 proceso\(s\) corriendo desde releases/v1 \(api, api-worker\)'
    }

    It 'un proceso que sigue en otro release es un fallo, aunque el resto esté bien' {
        $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t-", "PROC:api-worker`t99`tv2`tv2`t-") -Release 'v1' -ProcessManager 'pm2'
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'api-worker \(pid 99\) corre desde releases/v2'
    }

    It 'un proceso cuyo script viene de otro release es un fallo, aunque su directorio sea el del destino (F1)' {
        $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv2`t-") -Release 'v1' -ProcessManager 'pm2'
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'api \(pid 101\).*su script viene de releases/v2'
    }

    It 'un script fuera de releases/ o que no se puede leer también es un fallo (F1)' {
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`t!/srv/old/server.js`t-") -Release 'v1' -ProcessManager 'pm2').Text |
            Should -Match 'api \(pid 101\).*su script está fuera de releases/: /srv/old/server\.js'
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`t?`t-") -Release 'v1' -ProcessManager 'systemd').Text |
            Should -Match 'api \(pid 101\).*no se pudo leer qué script ejecuta'
    }

    It 'sin procesos, detenidos, fuera de releases/ o ilegibles: fallo' {
        (Invoke-ProcCheck -Lines @() -Release 'v1' -ProcessManager 'pm2').Text | Should -Match 'no hay procesos'
        (Invoke-ProcCheck -Lines @("PROC:api`t0`t-`t-`t-") -Release 'v1' -ProcessManager 'pm2').Text | Should -Match 'api no está corriendo'
        (Invoke-ProcCheck -Lines @("PROC:api`t5`t!/srv/old`t!/srv/old/server.js`t-") -Release 'v1' -ProcessManager 'pm2').Text | Should -Match 'corre desde /srv/old'
        (Invoke-ProcCheck -Lines @("PROC:api`t5`t?`t?`t-") -Release 'v1' -ProcessManager 'systemd').Text | Should -Match 'no se pudo leer'
        (Invoke-ProcCheck -Lines @('PM:unavailable') -Release 'v1' -ProcessManager 'pm2').Level | Should -Be 'error'
    }

    It 'un arranque con --eval, --print o un módulo que no es un archivo no se puede verificar: fallo que nombra la opción (V2-F1)' {
        foreach ($flag in '--eval', '-p', '--import data:') {
            $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t$flag") -Release 'v1' -ProcessManager 'pm2'
            $r.Level | Should -Be 'error'
            $r.Text | Should -Match ("api \(pid 101\) arranca con " + [regex]::Escape($flag) + ':.*no se puede verificar')
        }
    }

    It 'un argumento del arranque que resuelve a otro release es un fallo que nombra la ruta (V2-F1)' {
        $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t-`tv2/dist/server.js") -Release 'v1' -ProcessManager 'pm2'
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'api \(pid 101\) corre desde releases/v1, pero un argumento de su arranque apunta a releases/v2/dist/server\.js'
    }

    It 'las rutas del propio release no son un fallo' {
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t-`tv1/instrument.js") -Release 'v1' -ProcessManager 'pm2').Level | Should -Be 'ok'
    }

    It 'un arranque que no se pudo leer, o una línea sin ese campo, es un fallo (V2-F1)' {
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t?") -Release 'v1' -ProcessManager 'systemd').Text |
            Should -Match 'api \(pid 101\): no se pudo leer con qué opciones arrancó'
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1") -Release 'v1' -ProcessManager 'pm2').Level | Should -Be 'error'
    }

    It 'el directorio de otro release se informa primero' {
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv2`tv2`t--eval") -Release 'v1' -ProcessManager 'pm2').Text |
            Should -Match 'api \(pid 101\) corre desde releases/v2$'
    }

    # Lo que dice un sondeo que no terminó bien no se interpreta: puede faltar justo el proceso
    # que corre desde otro release.
    It 'un sondeo que terminó con un código distinto de 0 es un fallo, aunque sus líneas digan que todo está bien' {
        $r = ConvertTo-NodeProcessCheck -Lines @("PROC:api`t101`tv1`tv1`t-", 'PROBE:end') -ExitCode 3 -Release 'v1' -ProcessManager 'pm2'
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'el sondeo de procesos terminó con código 3'
    }

    It 'ssh que no conecta o se corta (255) es un fallo que lo dice, sin repetir lo que respondió' {
        $r = ConvertTo-NodeProcessCheck -Lines @('ssh: connect to host 192.0.2.10 port 22: Connection refused') -ExitCode 255 -Release 'v1' -ProcessManager 'pm2'
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'ssh'
        $r.Text | Should -Match '255'
        $r.Text | Should -Not -Match '192\.0\.2\.10'
    }

    It 'una salida vacía o sin la marca de fin es un fallo: llegó incompleta' {
        foreach ($lines in @(@(), @("PROC:api`t101`tv1`tv1`t-"), @('PM:unavailable'))) {
            $r = ConvertTo-NodeProcessCheck -Lines $lines -ExitCode 0 -Release 'v1' -ProcessManager 'pm2'
            $r.Level | Should -Be 'error'
            $r.Text | Should -Match 'incompleta'
        }
    }

    It 'Invoke-NodeApiActivation le pasa el código del sondeo: si el sondeo falla, la activación falla' {
        Mock Invoke-RemoteScript { 0 }
        # Sin -WithExitCode solo llegarían las líneas: sin el código, todo parece bien.
        Mock Invoke-RemoteScriptCapture { @("PROC:api`t101`tv1`tv1`t-", 'PROBE:end') }
        $ctx = @{
            Config = $script:Cfg; AppDir = '/opt/app/api'
            Ssh = [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' }
        }
        $info = [pscustomobject]@{ Details = @{ port = '3000' } }
        foreach ($case in @(@{ Code = 255; Level = 'error' }, @{ Code = 0; Level = 'ok' })) {
            $script:probeCode = $case.Code
            Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = @("PROC:api`t101`tv1`tv1`t-", 'PROBE:end'); ExitCode = $script:probeCode } } -ParameterFilter { $WithExitCode }
            $r = Invoke-NodeApiActivation -Release 'v1' -Info $info -Context $ctx 6>$null
            $r.Level | Should -Be $case.Level
        }
        Should -Invoke Invoke-RemoteScriptCapture -ParameterFilter { $WithExitCode -and $ScriptPrefix -eq 'psdevops_procs_nodeapi_' } -Times 2 -Exactly
    }
}

Describe 'Reinicio y healthcheck: los mismos del despliegue' {
    It 'New-NodeProcessScript arranca desde current, con el entrypoint y el .env de current' {
        $s = New-NodeProcessScript -AppDir '/opt/app/api' -Name 'api' -ProcessManager 'pm2' -Entrypoint 'dist/main.js' -Port '3000' -User 'deploy'
        $s | Should -Match 'ENTRY_PATH="/opt/app/api/current/dist/main\.js"'
        $s | Should -Match 'WORKING_DIR="/opt/app/api/current"'
        $s | Should -Match 'ENV_FILE="/opt/app/api/current/\.env"'
        $s | Should -Match 'PORT="3000"'
        $s | Should -Match 'pm2 delete'
    }

    It 'New-NodeHealthcheck usa basePath, retries e interval' {
        $h = New-NodeHealthcheck -Port '3000' -BasePath '/api/v1' -Retries 9 -Interval 4
        $h.Url | Should -Be 'http://127.0.0.1:3000/api/v1/health'
        $h.Script | Should -Match 'max_tries="9"'
        $h.Script | Should -Match 'sleep_time="4"'
    }

    It 'Publish-NodeApi -Apply usa los mismos dos helpers' {
        $src = Get-Content "$PSScriptRoot/../Functions/Publish-NodeApi.ps1" -Raw
        $src | Should -Match 'New-NodeProcessScript'
        $src | Should -Match 'New-NodeHealthcheck'
        $src | Should -Match "Get-ReleaseScript -ScriptName `"Install-NodeApi\.sh`""
    }
}

Describe 'Get-NodeApiManualRestart' {
    It 'pm2 con ecosystem: delete + start del ecosystem desde current' {
        Get-NodeApiManualRestart -Config $script:Cfg -AppDir '/opt/app/api' -Server 'srv-deploy' -Ecosystem 'ecosystem.config.json' |
            Should -Be "ssh srv-deploy 'cd /opt/app/api/current && pm2 delete ecosystem.config.json; pm2 start ecosystem.config.json --update-env && pm2 save'"
    }

    It 'pm2 sin ecosystem: el arranque directo del despliegue' {
        $c = Get-NodeApiManualRestart -Config $script:Cfg -AppDir '/opt/app/api' -Server 'srv-deploy'
        $c | Should -Match ([regex]::Escape('pm2 start /opt/app/api/current/server.js --name api --cwd /opt/app/api/current'))
    }

    It 'cada valor va citado para bash y el comando remoto, para PowerShell (V2-F5)' {
        $cfg = [pscustomobject]@{ Name = 'api'; Entrypoint = "dist/it's server.js"; ProcessManager = 'pm2' }
        $text = Get-NodeApiManualRestart -Config $cfg -AppDir '/opt/app/my api' -Server 'srv-deploy'
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $els = @($ast.EndBlock.Statements[0].PipelineElements[0].CommandElements | ForEach-Object { $_.SafeGetValue() })
        $els.Count | Should -Be 3
        $els[2] | Should -BeExactly ("cd '/opt/app/my api/current' && pm2 delete api; set -a && . ./.env && set +a && " +
            "pm2 start '/opt/app/my api/current/dist/it'\''s server.js' --name api --cwd '/opt/app/my api/current' --update-env && pm2 save")

        $text = Get-NodeApiManualRestart -Config $cfg -AppDir '/opt/app/my api' -Server 'srv-deploy' -Ecosystem 'ecosystem.config.json'
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        @($ast.EndBlock.Statements[0].PipelineElements[0].CommandElements)[2].SafeGetValue() |
            Should -BeExactly "cd '/opt/app/my api/current' && pm2 delete ecosystem.config.json; pm2 start ecosystem.config.json --update-env && pm2 save"
    }

    It 'una comilla doble en el ecosystem o el entrypoint no deja ninguna en el comando (V3-F1)' {
        $cfg = [pscustomobject]@{ Name = 'api'; Entrypoint = 'dist/"main".js'; ProcessManager = 'pm2' }
        foreach ($eco in '', 'eco "blue".json') {
            $text = Get-NodeApiManualRestart -Config $cfg -AppDir '/opt/app/api' -Server 'srv-deploy' -Ecosystem $eco
            $text | Should -Not -Match '"'
            $text | Should -Match ([regex]::Escape($(if ($eco) { "`$''eco \x22blue\x22.json''" } else { "`$''/opt/app/api/current/dist/\x22main\x22.js''" })))
        }
    }

    It 'systemd: reiniciar la unidad' {
        $c = Get-NodeApiManualRestart -Config ([pscustomobject]@{ Name = 'api'; ProcessManager = 'systemd' }) -AppDir '/opt/app/api' -Server 'srv-deploy'
        $c | Should -Be "ssh srv-deploy 'sudo systemctl restart api'"
    }
}

Describe 'Publish-NodeApi: modos -ShowReleases y -RollbackTo' {
    BeforeAll {
        Get-Module 'macss-devops' -All | Remove-Module -Force -ErrorAction SilentlyContinue
        Import-Module "$PSScriptRoot\..\macss-devops.psd1" -Force
        $script:cmd = Get-Command Publish-NodeApi
    }

    It 'tiene los mismos parameter sets que Publish-StaticWeb' {
        $sets = $script:cmd.ParameterSets.Name
        foreach ($s in 'ShowReleases', 'RollbackPlan', 'RollbackApply') { $sets | Should -Contain $s }
    }

    It '-RollbackTo sin -Plan ni -Apply es el plan' {
        $script:cmd.Parameters['Plan'].ParameterSets['RollbackPlan'].IsMandatory | Should -BeFalse
        $script:cmd.Parameters['Apply'].ParameterSets['RollbackApply'].IsMandatory | Should -BeTrue
        $script:cmd.Parameters['RollbackTo'].ParameterSets['RollbackPlan'].IsMandatory | Should -BeTrue
    }

    It '-EnvFile en los tres; -AutoApprove solo al aplicar; -AllowDirty no' {
        foreach ($s in 'ShowReleases', 'RollbackPlan', 'RollbackApply') {
            @($script:cmd.Parameters['EnvFile'].ParameterSets.Keys) | Should -Contain $s
        }
        @($script:cmd.Parameters['AutoApprove'].ParameterSets.Keys) | Should -Contain 'RollbackApply'
        @($script:cmd.Parameters['AutoApprove'].ParameterSets.Keys) | Should -Not -Contain 'RollbackPlan'
        @($script:cmd.Parameters['AllowDirty'].ParameterSets.Keys) | Should -Not -Contain 'RollbackApply'
    }
}
