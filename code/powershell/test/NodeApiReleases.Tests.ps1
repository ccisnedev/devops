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
    . "$PSScriptRoot/../Private/NodeApiBuild.ps1"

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
    # Un sondeo de procesos que terminó bien: sus líneas, quién escucha en el puerto (por defecto,
    # el pid 101 de la app), la marca de fin y código 0.
    function Invoke-ProcCheck([string[]]$Lines, [string]$Release, [string]$ProcessManager,
                              [string[]]$Listen = @("LISTEN:101`tapp`tnode")) {
        ConvertTo-NodeProcessCheck -Lines (@($Lines) + @($Listen) + 'PROBE:end') -ExitCode 0 -Release $Release `
            -ProcessManager $ProcessManager -Port '3000'
    }
    # Lo que devuelve Healthcheck.sh con el cuerpo de la respuesta (health.releaseField).
    function New-HealthLines([string]$Body) {
        @('Verificando health endpoint: http://127.0.0.1:3000/health', 'OK - Servidor respondiendo correctamente',
          "HEALTH:body:$([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Body)))")
    }
    function Invoke-HealthCheck([string]$Body, [string]$Field = 'release', [string]$Release = 'v1', [int]$ExitCode = 0) {
        ConvertTo-NodeHealthCheck -Lines (New-HealthLines $Body) -ExitCode $ExitCode -Url 'http://127.0.0.1:3000/health' `
            -ReleaseField $Field -Release $Release
    }
}

Describe 'Resolve-NodeHealthReleaseField' {
    It 'sin la clave, o sin health, no hay campo: vacío' {
        Resolve-NodeHealthReleaseField -PublishConfig @{ runtime = @{ processManager = 'pm2' } } | Should -BeExactly ''
        Resolve-NodeHealthReleaseField -PublishConfig @{ health = @{ retries = 3 } } | Should -BeExactly ''
        Resolve-NodeHealthReleaseField -PublishConfig $null | Should -BeExactly ''
    }

    It 'devuelve el nombre del campo declarado' {
        foreach ($f in 'release', 'app_release', 'releaseId', 'release-id') {
            Resolve-NodeHealthReleaseField -PublishConfig @{ health = @{ releaseField = $f } } | Should -BeExactly $f
        }
    }

    It 'un valor vacío, con puntos o espacios, o que no es un texto falla y dice qué espera' {
        foreach ($v in @('', '   ', 'build.release', 'my release', '$release', 7, $true, @('release'), @{ name = 'release' })) {
            { Resolve-NodeHealthReleaseField -PublishConfig @{ health = @{ releaseField = $v } } } |
                Should -Throw -ExpectedMessage '*health.releaseField*nombre de un campo*'
        }
        # Declarada sin valor ('releaseField:' en el YAML) no es lo mismo que no declararla.
        { Resolve-NodeHealthReleaseField -PublishConfig @{ health = @{ releaseField = $null } } } |
            Should -Throw -ExpectedMessage '*health.releaseField*'
    }

    It 'Resolve-NodeApiReleaseConfig lo lee de publish.yaml' {
        $root = Join-Path ([IO.Path]::GetTempPath()) "rf-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        New-Item -ItemType Directory -Path $root | Out-Null
        try {
            Set-Content (Join-Path $root 'package.json') '{"name":"api","version":"1.0.0"}'
            Set-Content (Join-Path $root 'publish.yaml') @('runtime:', '  processManager: pm2', 'health:', '  releaseField: release')
            (Resolve-NodeApiReleaseConfig -ProjectRoot $root).ReleaseField | Should -BeExactly 'release'
            Set-Content (Join-Path $root 'publish.yaml') @('runtime:', '  processManager: pm2')
            (Resolve-NodeApiReleaseConfig -ProjectRoot $root).ReleaseField | Should -BeExactly ''
            Set-Content (Join-Path $root 'publish.yaml') @('health:', '  releaseField: a.b')
            { Resolve-NodeApiReleaseConfig -ProjectRoot $root } | Should -Throw -ExpectedMessage '*health.releaseField*'
        } finally { Remove-Item -Recurse -Force $root }
    }
}

Describe 'ConvertTo-NodeHealthCheck' {
    It 'sin campo de release: responde es verde, sin leer el cuerpo' {
        $r = ConvertTo-NodeHealthCheck -Lines @('OK - Servidor respondiendo correctamente') -ExitCode 0 -Url 'http://127.0.0.1:3000/health' -Release 'v1'
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Be 'http://127.0.0.1:3000/health responde'
    }

    It 'un healthcheck que no respondió es un fallo, con o sin campo' {
        foreach ($f in '', 'release') {
            $r = ConvertTo-NodeHealthCheck -Lines @('ERROR: Healthcheck falló después de 6 intentos') -ExitCode 1 -Url 'http://127.0.0.1:3000/health' -ReleaseField $f -Release 'v1'
            $r.Level | Should -Be 'error'
            $r.Text | Should -Be 'el healthcheck falló en http://127.0.0.1:3000/health'
        }
    }

    It 'el campo con el release esperado es verde y lo dice' {
        $r = Invoke-HealthCheck '{"status":"ok","release":"v1.0.1+aaa1111"}' -Release 'v1.0.1+aaa1111'
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Be 'http://127.0.0.1:3000/health responde con release=v1.0.1+aaa1111'
    }

    It 'otro release es un fallo que dice el esperado y el recibido' {
        $r = Invoke-HealthCheck '{"status":"ok","release":"v1.0.2+bbb2222"}' -Release 'v1.0.1+aaa1111'
        $r.Level | Should -Be 'error'
        $r.Text | Should -Be ('http://127.0.0.1:3000/health responde con release=v1.0.2+bbb2222, pero se esperaba release=v1.0.1+aaa1111: ' +
            'el código que responde no es el de releases/v1.0.1+aaa1111')
    }

    It 'sin el campo, o con otro nombre en mayúsculas, es un fallo: no dice qué release responde' {
        foreach ($body in '{"status":"ok"}', '{"Release":"v1"}') {
            $r = Invoke-HealthCheck $body
            $r.Level | Should -Be 'error'
            $r.Text | Should -Match "no tiene el campo 'release' \(health\.releaseField\).*se esperaba release=v1"
        }
    }

    It 'un cuerpo que no es un objeto JSON es un fallo' {
        foreach ($body in 'ok', '', '["v1"]', '"v1"', '{"release":') {
            $r = Invoke-HealthCheck $body
            $r.Level | Should -Be 'error'
            $r.Text | Should -Match "no con un objeto JSON.*'release'.*se esperaba release=v1"
        }
    }

    It 'un campo que no es un texto es un fallo' {
        foreach ($body in '{"release":1}', '{"release":null}', '{"release":{"id":"v1"}}', '{"release":["v1"]}') {
            $r = Invoke-HealthCheck $body
            $r.Level | Should -Be 'error'
            $r.Text | Should -Match "el campo 'release' no es un texto.*se esperaba release=v1"
        }
    }

    It 'sin el cuerpo, o ilegible, es un fallo' {
        $r = ConvertTo-NodeHealthCheck -Lines @('OK - Servidor respondiendo correctamente') -ExitCode 0 -Url 'http://127.0.0.1:3000/health' -ReleaseField 'release' -Release 'v1'
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'no devolvió su respuesta'
        $r = ConvertTo-NodeHealthCheck -Lines @('HEALTH:body:%%%') -ExitCode 0 -Url 'http://127.0.0.1:3000/health' -ReleaseField 'release' -Release 'v1'
        $r.Level | Should -Be 'error'
    }

    It 'del cuerpo solo sale el valor del campo, limpio y acotado; nunca el resto' {
        $r = Invoke-HealthCheck ('{"token":"s3cr3t","release":"v2' + "`t`n" + ('x' * 300) + '"}')
        $r.Level | Should -Be 'error'
        $r.Text | Should -Not -Match 's3cr3t'
        $r.Text | Should -Not -Match "[`t`n]"
        $r.Text.Length | Should -BeLessThan 400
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
        $d.Actions[2] | Should -Match 'el puerto 3000 lo atiende uno de ellos'
        $sys = Get-NodeApiRollbackDetails -List (New-NodeList) -Target 'v1.0.1+aaa1111' -Config ([pscustomobject]@{
            Name = 'api'; ProcessManager = 'systemd'; HealthRetries = 6; HealthInterval = 3; BasePath = '' })
        $sys.Actions[0] | Should -Match 'systemctl restart api'
    }

    It 'sin health.releaseField: una fila de aviso que dice que no prueba qué código responde, sin bloquear' {
        $d = Rows (New-NodeList)
        $d.Notes['Identidad'].Level | Should -Be 'warn'
        $d.Notes['Identidad'].Text | Should -Be 'sin health.releaseField, la verificación solo detecta fallas operativas comunes y no prueba qué código responde'
        ($d.Actions -join "`n") | Should -Not -Match 'tiene que responder'
        @(Get-DeployPlanBlocker -Plan ([pscustomobject]@{ Sections = [ordered]@{ C = $d.Notes } })).Count | Should -Be 0
    }

    It 'con health.releaseField: el healthcheck tiene que responder el release destino' {
        $cfg = $script:Cfg.PSObject.Copy()
        $cfg | Add-Member -NotePropertyName ReleaseField -NotePropertyValue 'release'
        $d = Get-NodeApiRollbackDetails -List (New-NodeList) -Target 'v1.0.1+aaa1111' -Config $cfg
        $d.Notes['Identidad'].Level | Should -Be 'ok'
        $d.Notes['Identidad'].Text | Should -Be 'el healthcheck tiene que responder release=v1.0.1+aaa1111 (health.releaseField)'
        $d.Actions[1] | Should -Match ([regex]::Escape('que tiene que responder release=v1.0.1+aaa1111'))
    }

    It 'ningún valor del .env llega al plan: solo nombres y PORT' {
        $d = Rows (New-NodeList)
        $text = ($d.Notes.Values | ForEach-Object Text) -join ' '
        $text | Should -Not -Match '='
    }
}

Describe 'ConvertTo-NodeProcessCheck' {
    # PROC:<nombre>\t<pid>\t<release de su directorio>\t<release de su script>\t<arranque>\t<modo>
    # LISTEN:<pid>\t<app|child|pm2|other>\t<comando> | LISTEN:? | LISTEN:none
    It 'verifica si todos los procesos corren desde el release, directorio y script, y uno atiende el puerto' {
        $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t-`tfork", "PROC:api-worker`t102`tv1`tv1`t-`tfork") -Release 'v1' -ProcessManager 'pm2'
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Be '2 proceso(s) corriendo desde releases/v1 (api, api-worker); el puerto 3000 lo atiende api (pid 101)'
    }

    It 'un proceso que sigue en otro release es un fallo, aunque el resto esté bien' {
        $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t-`tfork", "PROC:api-worker`t99`tv2`tv2`t-`tfork") -Release 'v1' -ProcessManager 'pm2'
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'api-worker \(pid 99\) corre desde releases/v2'
    }

    It 'un proceso cuyo script viene de otro release es un fallo, aunque su directorio sea el del destino (F1)' {
        $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv2`t-`tfork") -Release 'v1' -ProcessManager 'pm2'
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'api \(pid 101\).*su script viene de releases/v2'
    }

    It 'un script fuera de releases/ o que no se puede leer también es un fallo (F1)' {
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`t!/srv/old/server.js`t-`tfork") -Release 'v1' -ProcessManager 'pm2').Text |
            Should -Match 'api \(pid 101\).*su script está fuera de releases/: /srv/old/server\.js'
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`t?`t-`t-") -Release 'v1' -ProcessManager 'systemd').Text |
            Should -Match 'api \(pid 101\).*no se pudo leer qué script ejecuta'
    }

    It 'sin procesos, detenidos, fuera de releases/ o ilegibles: fallo' {
        (Invoke-ProcCheck -Lines @() -Release 'v1' -ProcessManager 'pm2').Text | Should -Match 'no hay procesos'
        (Invoke-ProcCheck -Lines @("PROC:api`t0`t-`t-`t-`t-") -Release 'v1' -ProcessManager 'pm2').Text | Should -Match 'api no está corriendo'
        (Invoke-ProcCheck -Lines @("PROC:api`t5`t!/srv/old`t!/srv/old/server.js`t-`tfork") -Release 'v1' -ProcessManager 'pm2').Text | Should -Match 'corre desde /srv/old'
        (Invoke-ProcCheck -Lines @("PROC:api`t5`t?`t?`t-`t-") -Release 'v1' -ProcessManager 'systemd').Text | Should -Match 'no se pudo leer'
        (Invoke-ProcCheck -Lines @('PM:unavailable') -Release 'v1' -ProcessManager 'pm2').Level | Should -Be 'error'
        (Invoke-ProcCheck -Lines @('PM:ecosystem') -Release 'v1' -ProcessManager 'pm2').Text | Should -Match 'no se pudo leer el ecosystem'
    }

    It 'un arranque con código en línea no se puede verificar: fallo que nombra la opción (V2-F1)' {
        foreach ($flag in '--eval', '-p', '--run', '- (stdin)') {
            $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t$flag`tfork") -Release 'v1' -ProcessManager 'pm2'
            $r.Level | Should -Be 'error'
            $r.Text | Should -Match ("api \(pid 101\) arranca con " + [regex]::Escape($flag) + ':.*no sale de un archivo')
        }
    }

    It 'un arranque que no se pudo leer, o una línea sin ese campo, es un fallo (V2-F1)' {
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t?`t-") -Release 'v1' -ProcessManager 'systemd').Text |
            Should -Match 'api \(pid 101\): no se pudo leer con qué opciones arrancó'
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1") -Release 'v1' -ProcessManager 'pm2').Level | Should -Be 'error'
    }

    It 'el directorio de otro release se informa primero' {
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv2`tv2`t--eval`tfork") -Release 'v1' -ProcessManager 'pm2').Text |
            Should -Match 'api \(pid 101\) corre desde releases/v2$'
    }

    # Quién atiende el puerto del healthcheck (H6): el healthcheck no dice qué proceso respondió.
    It 'otro proceso en el puerto es un fallo que lo nombra, aunque los procesos de la app estén bien' {
        foreach ($pm in 'pm2', 'systemd') {
            $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t-`tfork") -Release 'v1' -ProcessManager $pm -Listen @("LISTEN:9960`tother`tnode")
            $r.Level | Should -Be 'error'
            $r.Text | Should -Be 'el puerto 3000 lo atiende el pid 9960 (node), que no es de la app'
        }
        # Uno de la app y otro que no (dos sockets, p. ej. con SO_REUSEPORT): también.
        $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t-`tfork") -Release 'v1' -ProcessManager 'pm2' -Listen @("LISTEN:101`tapp`tnode", "LISTEN:9960`tother`tnode")
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'pid 9960'
    }

    It 'si no se puede saber quién atiende el puerto, o nadie lo atiende, es un fallo' {
        $p = @("PROC:api`t101`tv1`tv1`t-`tfork")
        (Invoke-ProcCheck -Lines $p -Release 'v1' -ProcessManager 'pm2' -Listen @('LISTEN:?')).Text |
            Should -Match 'no se pudo identificar qué proceso escucha en el puerto 3000'
        (Invoke-ProcCheck -Lines $p -Release 'v1' -ProcessManager 'pm2' -Listen @('LISTEN:none')).Text |
            Should -Match 'ningún proceso escucha en el puerto 3000'
        (Invoke-ProcCheck -Lines $p -Release 'v1' -ProcessManager 'pm2' -Listen @()).Level | Should -Be 'error'
    }

    It 'systemd: el MainPID o un descendiente suyo atienden el puerto' {
        $p = @("PROC:api`t101`tv1`tv1`t-`t-")
        (Invoke-ProcCheck -Lines $p -Release 'v1' -ProcessManager 'systemd').Level | Should -Be 'ok'
        $r = Invoke-ProcCheck -Lines $p -Release 'v1' -ProcessManager 'systemd' -Listen @("LISTEN:202`tchild`tnode")
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Match 'el puerto 3000 lo atiende el pid 202 \(node\), hijo de api'
    }

    It 'pm2 en modo fork: tiene que atenderlo un proceso de la app, no un hijo ni el daemon' {
        $p = @("PROC:api`t101`tv1`tv1`t-`tfork")
        $r = Invoke-ProcCheck -Lines $p -Release 'v1' -ProcessManager 'pm2' -Listen @("LISTEN:202`tchild`tnode")
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'hijo de un proceso de la app: con pm2 tiene que atenderlo el proceso mismo'
        $r = Invoke-ProcCheck -Lines $p -Release 'v1' -ProcessManager 'pm2' -Listen @("LISTEN:50`tpm2`tPM2 v7.1.4: God")
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'el daemon de pm2 \(pid 50\), pero ningún proceso de la app corre en modo cluster'
    }

    It 'pm2 en modo cluster: el daemon tiene el socket, y vale si los workers de la app pasan' {
        $p = @("PROC:api`t101`tv1`tv1`t-`tcluster", "PROC:api`t102`tv1`tv1`t-`tcluster")
        $r = Invoke-ProcCheck -Lines $p -Release 'v1' -ProcessManager 'pm2' -Listen @("LISTEN:50`tpm2`tPM2 v7.1.4: God")
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Match 'el puerto 3000 lo atiende el daemon de pm2 \(modo cluster\)'
        # Un worker que no pasa sigue siendo un fallo.
        (Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t-`tcluster", "PROC:api`t102`tv2`tv2`t-`tcluster") -Release 'v1' -ProcessManager 'pm2' `
            -Listen @("LISTEN:50`tpm2`tPM2 v7.1.4: God")).Level | Should -Be 'error'
    }

    It 'del comando del proceso que escucha solo sale una línea corta' {
        $r = Invoke-ProcCheck -Lines @("PROC:api`t101`tv1`tv1`t-`tfork") -Release 'v1' -ProcessManager 'pm2' -Listen @("LISTEN:9`tother`t$('x' * 300)")
        $r.Text.Length | Should -BeLessThan 200
    }

    # Lo que dice un sondeo que no terminó bien no se interpreta: puede faltar justo el proceso
    # que corre desde otro release.
    It 'un sondeo que terminó con un código distinto de 0 es un fallo, aunque sus líneas digan que todo está bien' {
        $r = ConvertTo-NodeProcessCheck -Lines @("PROC:api`t101`tv1`tv1`t-`tfork", "LISTEN:101`tapp`tnode", 'PROBE:end') -ExitCode 3 -Release 'v1' -ProcessManager 'pm2' -Port '3000'
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'el sondeo de procesos terminó con código 3'
    }

    It 'ssh que no conecta o se corta (255) es un fallo que lo dice, sin repetir lo que respondió' {
        $r = ConvertTo-NodeProcessCheck -Lines @('ssh: connect to host 192.0.2.10 port 22: Connection refused') -ExitCode 255 -Release 'v1' -ProcessManager 'pm2' -Port '3000'
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'ssh'
        $r.Text | Should -Match '255'
        $r.Text | Should -Not -Match '192\.0\.2\.10'
    }

    It 'una salida vacía o sin la marca de fin es un fallo: llegó incompleta' {
        foreach ($lines in @(@(), @("PROC:api`t101`tv1`tv1`t-`tfork", "LISTEN:101`tapp`tnode"), @('PM:unavailable'))) {
            $r = ConvertTo-NodeProcessCheck -Lines $lines -ExitCode 0 -Release 'v1' -ProcessManager 'pm2' -Port '3000'
            $r.Level | Should -Be 'error'
            $r.Text | Should -Match 'incompleta'
        }
    }
}

Describe 'El Node con que corren los procesos (ADR 0031)' {
    # El séptimo campo de PROC: la versión de Node del proceso vivo ('-' binario nativo, '?' ilegible).

    It 'ConvertFrom-NodeProcessProbe lee el séptimo campo; sin él, el Node es ilegible' {
        $r = ConvertFrom-NodeProcessProbe -Lines @("PROC:api`t101`tv1`tv1`t-`tfork`tv22.11.0", "PROC:old`t102`tv1`tv1`t-`tfork", 'PROBE:end') -ExitCode 0 -ProcessManager pm2
        $r.Error | Should -BeNullOrEmpty
        $r.Procs[0].Node | Should -Be 'v22.11.0'
        $r.Procs[1].Node | Should -Be '?'
    }

    It 'ConvertFrom-NodeProcessProbe: una salida incompleta es un error, como en el sondeo de procesos' {
        (ConvertFrom-NodeProcessProbe -Lines @("PROC:api`t101`tv1`tv1`t-`tfork`tv22.1.0") -ExitCode 0 -ProcessManager pm2).Error | Should -Match 'incompleta'
        (ConvertFrom-NodeProcessProbe -Lines @() -ExitCode 255 -ProcessManager pm2).Error | Should -Match 'ssh'
        (ConvertFrom-NodeProcessProbe -Lines @('PM:unavailable', 'PROBE:end') -ExitCode 0 -ProcessManager pm2).Error | Should -Match 'no se encontró pm2'
    }

    It 'el mismo major que el build: ok, y lo dice' {
        $p = (ConvertFrom-NodeProcessProbe -Lines @("PROC:api`t101`tv1`tv1`t-`tfork`tv22.11.0", 'PROBE:end') -ExitCode 0 -ProcessManager pm2).Procs
        $r = Test-NodeProcessNodeMajor -Procs $p -ExpectedNodeMajor 22 -ProcessManager pm2
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Match 'Node 22'
    }

    It 'otro major (pm2 fork con interpreter): error, con el proceso, las versiones y qué revisar' {
        $p = (ConvertFrom-NodeProcessProbe -Lines @("PROC:api`t101`tv1`tv1`t-`tfork`tv20.20.2", 'PROBE:end') -ExitCode 0 -ProcessManager pm2).Procs
        $r = Test-NodeProcessNodeMajor -Procs $p -ExpectedNodeMajor 22 -ProcessManager pm2
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'api \(pid 101\) corre con Node v20\.20\.2'
        $r.Text | Should -Match 'Node 22'
        $r.Text | Should -Match 'interpreter'
        $r.Text | Should -Match 'allowNodeMajorMismatch'
    }

    It 'otro major en modo cluster: el texto apunta al node del daemon de pm2' {
        $p = (ConvertFrom-NodeProcessProbe -Lines @("PROC:api`t101`tv1`tv1`t-`tcluster`tv20.20.2", 'PROBE:end') -ExitCode 0 -ProcessManager pm2).Procs
        $r = Test-NodeProcessNodeMajor -Procs $p -ExpectedNodeMajor 22 -ProcessManager pm2
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'daemon de pm2'
    }

    It 'con runtime.allowNodeMajorMismatch: true, otro major es un aviso' {
        $p = (ConvertFrom-NodeProcessProbe -Lines @("PROC:api`t101`tv1`tv1`t-`tfork`tv20.20.2", 'PROBE:end') -ExitCode 0 -ProcessManager pm2).Procs
        $r = Test-NodeProcessNodeMajor -Procs $p -ExpectedNodeMajor 22 -ProcessManager pm2 -AllowMismatch
        $r.Level | Should -Be 'warn'
        $r.Text | Should -Match 'v20\.20\.2'
    }

    It 'un Node ilegible es un error; un proceso detenido o un binario nativo no cuentan' {
        $p = (ConvertFrom-NodeProcessProbe -Lines @("PROC:api`t101`tv1`tv1`t-`t-`t?", 'PROBE:end') -ExitCode 0 -ProcessManager systemd).Procs
        $r = Test-NodeProcessNodeMajor -Procs $p -ExpectedNodeMajor 22 -ProcessManager systemd
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'no se pudo leer con qué Node corre'
        $p = (ConvertFrom-NodeProcessProbe -Lines @("PROC:api`t101`tv1`tv1`t-`t-`t-", "PROC:jobs`t0`t-`t-`t-`t-`t-", 'PROBE:end') -ExitCode 0 -ProcessManager systemd).Procs
        (Test-NodeProcessNodeMajor -Procs $p -ExpectedNodeMajor 22 -ProcessManager systemd).Level | Should -Be 'ok'
    }

    It 'sin el major del build (un release anterior a este registro): no se compara, y lo dice' {
        $p = (ConvertFrom-NodeProcessProbe -Lines @("PROC:api`t101`tv1`tv1`t-`tfork`tv20.20.2", 'PROBE:end') -ExitCode 0 -ProcessManager pm2).Procs
        $r = Test-NodeProcessNodeMajor -Procs $p -ExpectedNodeMajor 0 -ProcessManager pm2
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Match 'no registra'
        $r.Text | Should -Match 'v20\.20\.2'
    }

    It 'ConvertTo-NodeProcessCheck con -ExpectedNodeMajor: otro major es un fallo de la verificación' {
        $r = ConvertTo-NodeProcessCheck -Lines @("PROC:api`t101`tv1`tv1`t-`tfork`tv20.20.2", "LISTEN:101`tapp`tnode", 'PROBE:end') -ExitCode 0 `
            -Release 'v1' -ProcessManager pm2 -Port '3000' -ExpectedNodeMajor 22
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'corre con Node v20'
        $r = ConvertTo-NodeProcessCheck -Lines @("PROC:api`t101`tv1`tv1`t-`tfork`tv22.3.0", "LISTEN:101`tapp`tnode", 'PROBE:end') -ExitCode 0 `
            -Release 'v1' -ProcessManager pm2 -Port '3000' -ExpectedNodeMajor 22
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Match 'Node 22'
    }

    It 'Invoke-NodeApiActivation compara con el node_major que registra el release destino' {
        $ctx = @{
            Config = $script:Cfg; AppDir = '/opt/app/api'
            Ssh = [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' }
        }
        Mock Invoke-RemoteScript { 0 }
        Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = @('OK'); ExitCode = 0 } } -ParameterFilter { $ScriptPrefix -eq 'psdevops_health_nodeapi_' }
        Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = @("PROC:api`t101`tv1`tv1`t-`tfork`tv20.20.2", "LISTEN:101`tapp`tnode", 'PROBE:end'); ExitCode = 0 } } -ParameterFilter { $ScriptPrefix -eq 'psdevops_procs_nodeapi_' }
        $r = Invoke-NodeApiActivation -Release 'v1' -Info ([pscustomobject]@{ Details = @{ port = '3000'; node_major = '22' } }) -Context $ctx 6>$null
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'corre con Node v20\.20\.2'
        $r = Invoke-NodeApiActivation -Release 'v1' -Info ([pscustomobject]@{ Details = @{ port = '3000'; node_major = '20' } }) -Context $ctx 6>$null
        $r.Level | Should -Be 'ok'
    }

    It 'Invoke-NodeApiActivation con AllowNodeMajorMismatch en la config: otro major no falla' {
        $cfg = $script:Cfg.PSObject.Copy()
        $cfg | Add-Member -NotePropertyName AllowNodeMajorMismatch -NotePropertyValue $true
        $ctx = @{ Config = $cfg; AppDir = '/opt/app/api'; Ssh = [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' } }
        Mock Invoke-RemoteScript { 0 }
        Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = @('OK'); ExitCode = 0 } } -ParameterFilter { $ScriptPrefix -eq 'psdevops_health_nodeapi_' }
        Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = @("PROC:api`t101`tv1`tv1`t-`tfork`tv20.20.2", "LISTEN:101`tapp`tnode", 'PROBE:end'); ExitCode = 0 } } -ParameterFilter { $ScriptPrefix -eq 'psdevops_procs_nodeapi_' }
        $r = Invoke-NodeApiActivation -Release 'v1' -Info ([pscustomobject]@{ Details = @{ port = '3000'; node_major = '22' } }) -Context $ctx 6>$null
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Match 'AVISO'
    }

    It 'Resolve-NodeApiReleaseConfig lee runtime.allowNodeMajorMismatch' {
        $root = Join-Path ([IO.Path]::GetTempPath()) "nm-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        New-Item -ItemType Directory -Path $root | Out-Null
        try {
            Set-Content (Join-Path $root 'package.json') '{"name":"api","version":"1.0.0"}'
            Set-Content (Join-Path $root 'publish.yaml') @('runtime:', '  processManager: pm2', '  allowNodeMajorMismatch: true')
            (Resolve-NodeApiReleaseConfig -ProjectRoot $root).AllowNodeMajorMismatch | Should -BeTrue
            Set-Content (Join-Path $root 'publish.yaml') @('runtime:', '  processManager: pm2')
            (Resolve-NodeApiReleaseConfig -ProjectRoot $root).AllowNodeMajorMismatch | Should -BeFalse
        } finally { Remove-Item -Recurse -Force $root }
    }
}

Describe 'Invoke-NodeApiActivation' {
    BeforeAll {
        $script:Ctx = @{
            Config = $script:Cfg; AppDir = '/opt/app/api'
            Ssh = [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' }
        }
        $script:Info = [pscustomobject]@{ Details = @{ port = '3000' } }
    }

    It 'le pasa el código del sondeo: si el sondeo falla, la activación falla' {
        Mock Invoke-RemoteScript { 0 }
        Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = @('OK - Servidor respondiendo correctamente'); ExitCode = 0 } } -ParameterFilter { $ScriptPrefix -eq 'psdevops_health_nodeapi_' }
        foreach ($case in @(@{ Code = 255; Level = 'error' }, @{ Code = 0; Level = 'ok' })) {
            $script:probeCode = $case.Code
            Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = @("PROC:api`t101`tv1`tv1`t-`tfork", "LISTEN:101`tapp`tnode", 'PROBE:end'); ExitCode = $script:probeCode } } -ParameterFilter { $WithExitCode -and $ScriptPrefix -eq 'psdevops_procs_nodeapi_' }
            $r = Invoke-NodeApiActivation -Release 'v1' -Info $script:Info -Context $script:Ctx 6>$null
            $r.Level | Should -Be $case.Level
        }
        Should -Invoke Invoke-RemoteScriptCapture -ParameterFilter { $WithExitCode -and $ScriptPrefix -eq 'psdevops_procs_nodeapi_' } -Times 2 -Exactly
    }

    It 'le pasa al sondeo el puerto del release, para saber quién lo atiende' {
        Mock Invoke-RemoteScript { 0 }
        Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = @('OK'); ExitCode = 0 } } -ParameterFilter { $ScriptPrefix -eq 'psdevops_health_nodeapi_' }
        Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = @("PROC:api`t101`tv1`tv1`t-`tfork", "LISTEN:101`tapp`tnode", 'PROBE:end'); ExitCode = 0 } } -ParameterFilter { $ScriptPrefix -eq 'psdevops_procs_nodeapi_' }
        $r = Invoke-NodeApiActivation -Release 'v1' -Info $script:Info -Context $script:Ctx 6>$null
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Match 'el puerto 3000 lo atiende api \(pid 101\)'
        Should -Invoke Invoke-RemoteScriptCapture -ParameterFilter { $ScriptPrefix -eq 'psdevops_procs_nodeapi_' -and $ScriptContent -match 'PORT="3000"' } -Times 1 -Exactly
    }

    It 'con health.releaseField, un healthcheck que responde otro release es un fallo, antes de sondear los procesos' {
        $cfg = $script:Cfg.PSObject.Copy()
        $cfg | Add-Member -NotePropertyName ReleaseField -NotePropertyValue 'release'
        $ctx = @{ Config = $cfg; AppDir = $script:Ctx.AppDir; Ssh = $script:Ctx.Ssh }
        Mock Invoke-RemoteScript { 0 }
        Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = (New-HealthLines '{"release":"v0"}'); ExitCode = 0 } } -ParameterFilter { $ScriptPrefix -eq 'psdevops_health_nodeapi_' }
        Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = @("PROC:api`t101`tv1`tv1`t-`tfork", "LISTEN:101`tapp`tnode", 'PROBE:end'); ExitCode = 0 } } -ParameterFilter { $ScriptPrefix -eq 'psdevops_procs_nodeapi_' }
        $r = Invoke-NodeApiActivation -Release 'v1' -Info $script:Info -Context $ctx 6>$null
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'responde con release=v0, pero se esperaba release=v1'
        Should -Invoke Invoke-RemoteScriptCapture -ParameterFilter { $ScriptPrefix -eq 'psdevops_health_nodeapi_' -and $ScriptContent -match 'RETURN_BODY="1"' } -Times 1 -Exactly
        Should -Invoke Invoke-RemoteScriptCapture -ParameterFilter { $ScriptPrefix -eq 'psdevops_procs_nodeapi_' } -Times 0 -Exactly

        Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = (New-HealthLines '{"release":"v1"}'); ExitCode = 0 } } -ParameterFilter { $ScriptPrefix -eq 'psdevops_health_nodeapi_' }
        $r = Invoke-NodeApiActivation -Release 'v1' -Info $script:Info -Context $ctx 6>$null
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Match '^http://127\.0\.0\.1:3000/api/v1/health responde con release=v1 y 1 proceso\(s\)'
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

    It 'New-NodeHealthcheck usa basePath, retries e interval, y pide el cuerpo solo con health.releaseField' {
        $h = New-NodeHealthcheck -Port '3000' -BasePath '/api/v1' -Retries 9 -Interval 4
        $h.Url | Should -Be 'http://127.0.0.1:3000/api/v1/health'
        $h.Script | Should -Match 'max_tries="9"'
        $h.Script | Should -Match 'sleep_time="4"'
        $h.Script | Should -Match 'RETURN_BODY="0"'
        (New-NodeHealthcheck -Port '3000' -ReleaseField 'release').Script | Should -Match 'RETURN_BODY="1"'
    }

    It 'Healthcheck.sh: cada intento tiene un tope (10 s, 5 para conectar) y cortarlo es un intento fallido' {
        # El comportamiento, con una app que no responde, está en Healthcheck.container.test.sh.
        $s = (New-NodeHealthcheck -Port '3000').Script
        $s | Should -Match 'max_time=10;; esac'
        $s | Should -Match 'connect_timeout=5'
        $s | Should -Match '--connect-timeout "\$connect_timeout" --max-time "\$max_time"'
        $t = Get-BashScript -ScriptName 'Healthcheck.sh' -Placeholders @{ '__HEALTHURL__' = 'http://127.0.0.1:1/health'; '__TIMEOUT__' = '4' }
        $t | Should -Match 'max_time="4"'
    }

    It 'Healthcheck.sh: no pasa por un proxy del entorno (http_proxy, ALL_PROXY)' {
        (New-NodeHealthcheck -Port '3000').Script | Should -Match "curl [^\n]*--noproxy '\*'"
    }

    It 'Healthcheck.sh: exige un código 2xx, no sigue redirecciones y el error dice el código' {
        $s = (New-NodeHealthcheck -Port '3000').Script
        $s | Should -Match "-w '%\{http_code\}'"
        $s | Should -Match '0:2\[0-9\]\[0-9\]\)'
        $s | Should -Match 'respondió HTTP \$code'
        $s | Should -Not -Match 'curl -f'
        $s | Should -Not -Match '(?m)^\s*curl [^\n]*(\s-L\b|--location)'
    }

    It 'Invoke-NodeHealthcheck: el mismo healthcheck, con su código y sin imprimir el cuerpo' {
        Mock Invoke-RemoteScriptCapture { [pscustomobject]@{ Lines = (New-HealthLines '{"release":"v1"}'); ExitCode = 0 } }
        $ssh = @{ User = 'deploy'; IP = '192.0.2.10'; Port = 22; KeyPath = 'k' }
        $out = Invoke-NodeHealthcheck -Port '3000' -Retries 2 -Interval 1 -ReleaseField 'release' -Release 'v1' -Ssh $ssh 6>&1
        $printed = ($out | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { "$($_.MessageData)" }) -join "`n"
        $result = $out | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] } | Select-Object -Last 1
        $result.Level | Should -Be 'ok'
        $result.Url | Should -Be 'http://127.0.0.1:3000/health'
        $printed | Should -Match 'OK - Servidor respondiendo correctamente'
        $printed | Should -Not -Match 'HEALTH:body'
        Should -Invoke Invoke-RemoteScriptCapture -ParameterFilter { $WithExitCode -and $ScriptPrefix -eq 'psdevops_health_nodeapi_' } -Times 1 -Exactly
    }

    It 'Publish-NodeApi -Apply usa el mismo reinicio y el mismo healthcheck que el rollback' {
        $src = Get-Content "$PSScriptRoot/../Functions/Publish-NodeApi.ps1" -Raw
        $rel = Get-Content "$PSScriptRoot/../Private/NodeApiReleases.ps1" -Raw
        $src | Should -Match 'New-NodeProcessScript'
        $src | Should -Match 'Invoke-NodeHealthcheck'
        $rel | Should -Match '(?s)function Invoke-NodeApiActivation.*Invoke-NodeHealthcheck'
        # Nadie más arma el healthcheck por su cuenta.
        $src | Should -Not -Match 'New-NodeHealthcheck'
        $src | Should -Match 'Resolve-NodeHealthReleaseField'
        $src | Should -Match "Get-ReleaseScript -ScriptName `"Install-NodeApi\.sh`""
    }

    It 'el plan y el resumen de -Apply del despliegue muestran la fila de identidad' {
        $src = Get-Content "$PSScriptRoot/../Functions/Publish-NodeApi.ps1" -Raw
        ([regex]::Matches($src, 'Get-NodeReleaseIdentityRow')).Count | Should -BeGreaterOrEqual 2
        $row = Get-NodeReleaseIdentityRow -ReleaseField '' -Release 'v1'
        $row.Level | Should -Be 'warn'
        $row = Get-NodeReleaseIdentityRow -ReleaseField 'release' -Release 'v1'
        $row.Level | Should -Be 'ok'
        $row.Text | Should -Be 'el healthcheck tiene que responder release=v1 (health.releaseField)'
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
