# Pester (v5) — cada app del ecosystem de pm2 que corre un release tiene que tener su cwd en
# 'current' (#148, continuación de #110).
#
# Sin él, pm2 registra la carpeta física del release, y un 'pm2 restart', un 'pm2 resurrect' o un
# cambio de 'current' siguen corriendo ese release sin ninguna señal. Lo mismo con un script
# absoluto que apunta a releases/: pm2 guarda pm_exec_path = path.resolve(cwd, script). Ahora el
# despliegue falla antes de mover 'current':
#   - el plan (y -Apply, antes de armar) lee como datos el ecosystem generado o un .json a mano;
#   - el servidor evalúa el ecosystem como pm2 (.json como expresión con vm, .cjs/.js con require,
#     desde la carpeta del release) en Install-NodeApi.sh, antes de mover 'current', y en
#     Manage-NodeProcess.sh, antes de 'pm2 delete'; ReleaseCheck-NodeApi.sh lo usa en el plan y en
#     el cambio de un rollback. Los tres scripts llevan el mismo bloque.
#
# La misma tabla de casos corre contra la regla de PowerShell y contra el programa node del
# servidor, para que el plan y el servidor no puedan discrepar.

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"
    . "$PSScriptRoot/../Private/DeployPlan.ps1"
    . "$PSScriptRoot/../Private/ReleaseHelpers.ps1"
    . "$PSScriptRoot/../Private/NodeApiReleases.ps1"
    . "$PSScriptRoot/../Private/Pm2EcosystemCwd.ps1"

    $script:Current = '/opt/app/demo/current'
    $script:ScriptsDir = Join-Path $PSScriptRoot '../Private/scripts'
    $script:BlockScripts = @('Install-NodeApi.sh', 'Manage-NodeProcess.sh', 'ReleaseCheck-NodeApi.sh')

    # El bloque entre las marcas, tal como está en un script.
    function Get-EcosystemCwdBlock([string]$ScriptName) {
        $text = (Get-Content -LiteralPath (Join-Path $script:ScriptsDir $ScriptName) -Raw) -replace "`r`n", "`n"
        $m = [regex]::Match($text, '(?s)# >>> macss_ecosystem_cwd.*?# <<< macss_ecosystem_cwd')
        if (-not $m.Success) { throw "$ScriptName no tiene el bloque macss_ecosystem_cwd" }
        return $m.Value
    }

    # El programa node del bloque, corrido con el node local sobre un ecosystem escrito en una
    # carpeta temporal. -Extra: otros archivos de esa carpeta (nombre -> contenido).
    function Invoke-EcosystemCwdNode([string]$FileName, [string]$Content, [switch]$Bom, [hashtable]$Extra = @{}) {
        $block = Get-EcosystemCwdBlock 'Install-NodeApi.sh'
        $js = [regex]::Match($block, "node -e '([^']*)'").Groups[1].Value
        if (-not $js) { throw 'no se encontró el programa node en el bloque' }
        $dir = Join-Path ([IO.Path]::GetTempPath()) "eco-cwd-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            foreach ($k in $Extra.Keys) { [IO.File]::WriteAllText((Join-Path $dir $k), $Extra[$k]) }
            [IO.File]::WriteAllText((Join-Path $dir $FileName), $Content, [Text.UTF8Encoding]::new([bool]$Bom))
            Push-Location $dir
            # Como en el servidor: el nombre del archivo, relativo a la carpeta en que corre node.
            try { $out = @(& node -e $js $FileName $script:Current 2>&1 | ForEach-Object { "$_" }) } finally { Pop-Location }
            return [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $out }
        } finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # Los nombres de las apps que rechaza el programa node, de sus líneas '  - <nombre>: ...'.
    function Get-NodeBadNames($Run) {
        @($Run.Lines | ForEach-Object { if ($_ -match '^MACSS_ECO:  - (.+?): ') { $Matches[1] } })
    }

    $script:HasNode = [bool](Get-Command node -ErrorAction SilentlyContinue)

    # Un repositorio git con estos archivos commiteados (nombre -> contenido).
    function New-EcoRepo([hashtable]$Files, [hashtable]$Untracked = @{}, [switch]$Bom) {
        $dir = Join-Path ([IO.Path]::GetTempPath()) "eco-repo-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        & git -C $dir init -q 2>&1 | Out-Null
        foreach ($k in $Files.Keys) { [IO.File]::WriteAllText((Join-Path $dir $k), $Files[$k], [Text.UTF8Encoding]::new([bool]$Bom)) }
        Set-Content -LiteralPath (Join-Path $dir 'package.json') -Value '{"name":"demo","version":"1.0.0"}'
        & git -C $dir add -A 2>&1 | Out-Null
        & git -C $dir -c user.email=t@example.test -c user.name=t commit -q -m init 2>&1 | Out-Null
        foreach ($k in $Untracked.Keys) { Set-Content -LiteralPath (Join-Path $dir $k) -Value $Untracked[$k] }
        return $dir
    }
}

Describe 'La regla: cada app con cwd en current y su script fuera de releases/' {

    # Bad: las apps que la regla nombra (vacío si acepta el ecosystem). Cannot: pm2 no podría
    # arrancarlo (el servidor sale con 8).
    $cases = @(
        @{ What = 'sin cwd'; Json = '{"apps":[{"name":"api","script":"server.js"}]}'; Bad = @('api') }
        @{ What = 'cwd = current'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current"}]}'; Bad = @() }
        @{ What = 'cwd = current/ (barra final)'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current/"}]}'; Bad = @() }
        @{ What = 'cwd dentro de current'; Json = '{"apps":[{"name":"api","script":"w.js","cwd":"/opt/app/demo/current/worker"}]}'; Bad = @() }
        @{ What = 'cwd con doble barra'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo//current"}]}'; Bad = @() }
        @{ What = 'cwd relativo (pm2 lo resuelve contra el release físico)'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"worker"}]}'; Bad = @('api') }
        @{ What = 'cwd "."'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"."}]}'; Bad = @('api') }
        @{ What = 'cwd en una carpeta de releases'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/releases/v1"}]}'; Bad = @('api') }
        @{ What = 'cwd que sale de current con ..'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current/../releases/v1"}]}'; Bad = @('api') }
        @{ What = 'cwd que solo empieza como current'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current-old"}]}'; Bad = @('api') }
        @{ What = 'cwd que no es un texto'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":42}]}'; Bad = @('api') }
        @{ What = 'varias apps, solo una sin cwd'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current"},{"name":"worker","script":"worker.js"}]}'; Bad = @('worker') }
        @{ What = 'una lista de apps sin la clave apps'; Json = '[{"name":"api","script":"server.js"}]'; Bad = @('api') }
        @{ What = 'una sola app sin la clave apps'; Json = '{"name":"api","script":"server.js","cwd":"/opt/app/demo/current"}'; Bad = @() }
        @{ What = 'la clave pm2 en lugar de apps (alias de pm2)'; Json = '{"pm2":[{"name":"api","script":"server.js"}]}'; Bad = @('api') }
        @{ What = 'una app sin nombre se nombra por su script'; Json = '{"apps":[{"script":"dist/worker.js"}]}'; Bad = @('worker') }
        @{ What = 'script absoluto dentro de releases (pm2 guarda esa ruta)'; Json = '{"apps":[{"name":"api","cwd":"/opt/app/demo/current","script":"/opt/app/demo/releases/v1/dist/main.js"}]}'; Bad = @('api') }
        @{ What = 'script relativo que sale de current hacia releases'; Json = '{"apps":[{"name":"api","cwd":"/opt/app/demo/current","script":"../releases/v1/server.js"}]}'; Bad = @('api') }
        @{ What = 'script absoluto dentro de current'; Json = '{"apps":[{"name":"api","cwd":"/opt/app/demo/current","script":"/opt/app/demo/current/dist/main.js"}]}'; Bad = @() }
        @{ What = 'script absoluto fuera de la app (un binario del sistema)'; Json = '{"apps":[{"name":"api","cwd":"/opt/app/demo/current","script":"/usr/local/bin/tool"}]}'; Bad = @() }
        @{ What = 'cmd como alias de script'; Json = '{"apps":[{"name":"api","cwd":"/opt/app/demo/current","cmd":"/opt/app/demo/releases/v1/server.js"}]}'; Bad = @('api') }
        @{ What = 'con BOM UTF-8 (pm2 lo carga igual)'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current"}]}'; Bom = $true; Bad = @() }
        @{ What = 'comentarios y comas finales (pm2 lo evalúa como expresión)'; Json = "{`n  // la api`n  `"apps`": [ { `"name`": `"api`", `"script`": `"server.js`", /* sin cwd */ }, ],`n}"; Bad = @('api') }
        @{ What = 'comillas simples y claves sin comillas'; Json = "{ apps: [ { name: 'api', script: 'server.js', cwd: '/opt/app/demo/current' } ] }"; Bad = @() }
        @{ What = 'una app sin script: pm2 no podría arrancarla'; Json = '{"apps":[{"name":"api","cwd":"/opt/app/demo/current"}]}'; Bad = @(); Cannot = $true }
        @{ What = 'un comentario // al final sin salto de línea: pm2 no puede evaluarlo'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current"}]} // fin'; Bad = @(); Cannot = $true }
        @{ What = 'un comentario // al final con salto de línea'; Json = "{`"apps`":[{`"name`":`"api`",`"script`":`"server.js`",`"cwd`":`"/opt/app/demo/current`"}]} // fin`n"; Bad = @() }
        @{ What = 'una URL en un comentario /* */ al final sin salto de línea: pm2 lo carga'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current"}]} /* http://example.test/x */'; Bad = @() }
        @{ What = 'una URL en la última línea no es un comentario'; Json = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current","env":{"URL":"http://example.test/x"}}]}'; Bad = @() }
    )

    It 'PowerShell: <What>' -ForEach $cases {
        $json = if ($Bom) { [char]0xFEFF + $Json } else { $Json }
        $r = Get-Pm2EcosystemCwdProblem -Json $json -Current $script:Current
        $r.ParseError | Should -BeNullOrEmpty
        if ($Cannot) { $r.Cannot | Should -Not -BeNullOrEmpty } else { $r.Cannot | Should -BeNullOrEmpty }
        @($r.Bad | ForEach-Object { $_.Name }) | Should -Be $Bad
    }

    It 'node (servidor): <What>' -ForEach $cases -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        $run = Invoke-EcosystemCwdNode -FileName 'ecosystem.config.json' -Content $Json -Bom:([bool]$Bom)
        $expected = if ($Cannot) { 2 } elseif ($Bad.Count) { 1 } else { 0 }
        $run.Code | Should -Be $expected
        Get-NodeBadNames $run | Should -Be $Bad
    }

    It 'los dos nombran el problema igual: sin cwd, el cwd o el script' {
        $r = Get-Pm2EcosystemCwdProblem -Current $script:Current -Json '{"apps":[{"name":"a","script":"s.js"},{"name":"b","script":"s.js","cwd":"jobs"},{"name":"c","cwd":"/opt/app/demo/current","script":"/opt/app/demo/releases/v1/s.js"}]}'
        @($r.Bad | ForEach-Object { $_.Problem }) | Should -Be @('sin cwd', 'cwd "jobs"', 'script "/opt/app/demo/releases/v1/s.js" dentro de releases/')
    }

    It 'PowerShell: un .json que no se puede leer como datos es un error de lectura, no un veredicto' {
        $r = Get-Pm2EcosystemCwdProblem -Json '{"apps":[{"name":"api","script":"s.js","cwd":"/opt/app/demo" + "/current"}]}' -Current $script:Current
        $r.ParseError | Should -Not -BeNullOrEmpty
        @($r.Bad).Count | Should -Be 0
    }

    It 'node (servidor): un .json que es una expresión JavaScript se evalúa como en pm2' -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        $run = Invoke-EcosystemCwdNode -FileName 'ecosystem.config.json' -Content '{"apps":[{"name":"api","script":"s.js","cwd":"/opt/app/demo" + "/current"}]}'
        $run.Code | Should -Be 0
    }

    It 'node (servidor): un .json no ve require ni module, como en pm2 (sale con 2)' -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        # pm2 lo evalúa desde su propio módulo, donde require no es global: un .json que lo usa
        # pasaría aquí y fallaría en pm2 con 'current' ya movido.
        $run = Invoke-EcosystemCwdNode -FileName 'ecosystem.config.json' -Content '{"apps":[{"name":"api","script":"s.js","cwd":require("path").join("/opt/app/demo","current")}]}'
        $run.Code | Should -Be 2
        ($run.Lines -join "`n") | Should -Match 'require is not defined'
    }

    It 'node (servidor): un .json que no es una expresión válida no se puede evaluar (sale con 2)' -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        $run = Invoke-EcosystemCwdNode -FileName 'ecosystem.config.json' -Content '{ apps: ['
        $run.Code | Should -Be 2
        ($run.Lines -join "`n") | Should -Match 'MACSS_ECO:'
    }

    It 'node (servidor): un .json que no termina se corta como en pm2 (timeout de vm)' -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        $run = Invoke-EcosystemCwdNode -FileName 'ecosystem.config.json' -Content '(function () { while (true) {} })()'
        $run.Code | Should -Be 2
    }

    It 'node (servidor): un .js se evalúa con require, desde su propia carpeta' -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        # Lee un archivo relativo a process.cwd(), como muchos ecosystems leen .env: pm2 lo corre
        # desde la carpeta del release (Manage-NodeProcess.sh hace cd current), y la revisión también.
        $js = 'const fs = require("fs"); fs.readFileSync("ecosystem.config.js"); module.exports = { apps: [{ name: "api", script: "server.js", cwd: "/opt/app/demo/current" }, { name: "jobs", script: "jobs.js", cwd: __dirname }] };'
        $run = Invoke-EcosystemCwdNode -FileName 'ecosystem.config.js' -Content $js
        $run.Code | Should -Be 1
        Get-NodeBadNames $run | Should -Be @('jobs')
    }

    It 'node (servidor): un .cjs que lanza un error no se puede evaluar (sale con 2) y dice por qué' -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        $run = Invoke-EcosystemCwdNode -FileName 'ecosystem.config.cjs' -Content 'throw new Error("boom del ecosystem");'
        $run.Code | Should -Be 2
        ($run.Lines -join "`n") | Should -Match 'boom del ecosystem'
    }

    It 'node (servidor): un ecosystem.config.js ESM no se toma por una app sin cwd' -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        # Con "type": "module", require devuelve el namespace del módulo (Node >= 20.19/22.12) o
        # falla (antes): pm2 tampoco encuentra apps. No es "#1: sin cwd".
        $run = Invoke-EcosystemCwdNode -FileName 'ecosystem.config.js' -Content 'export default { apps: [{ name: "api", script: "server.js", cwd: "/opt/app/demo/current" }] };' `
            -Extra @{ 'package.json' = '{"type":"module"}' }
        $run.Code | Should -Be 2
        ($run.Lines -join "`n") | Should -Match '(?i)esm|es module'
        Get-NodeBadNames $run | Should -Be @()
    }

    It 'node (servidor): lo que imprime el propio ecosystem no cuenta como veredicto' -Skip:(-not (Get-Command node -ErrorAction SilentlyContinue)) {
        $js = 'console.log("  - api: ruido"); module.exports = { apps: [{ name: "api", script: "server.js", cwd: "/opt/app/demo/current" }] };'
        $run = Invoke-EcosystemCwdNode -FileName 'ecosystem.config.js' -Content $js
        $run.Code | Should -Be 0
        Get-NodeBadNames $run | Should -Be @()
    }
}

Describe 'El bloque del servidor' {

    It 'es idéntico en <_>' -ForEach @('Manage-NodeProcess.sh', 'ReleaseCheck-NodeApi.sh') {
        (Get-EcosystemCwdBlock $_) | Should -BeExactly (Get-EcosystemCwdBlock 'Install-NodeApi.sh')
    }

    It 'busca los archivos en el orden en que los usa pm2 aquí (.json, .cjs, .js)' {
        Get-EcosystemCwdBlock 'Install-NodeApi.sh' | Should -Match 'for f in ecosystem\.config\.json ecosystem\.config\.cjs ecosystem\.config\.js'
    }

    It 'evalúa el .json como pm2: vm, con timeout, sin el BOM' {
        $b = Get-EcosystemCwdBlock 'Install-NodeApi.sh'
        $b | Should -Match 'vm\.runInThisContext\("\(" \+ src \+ "\)"'
        $b | Should -Match 'timeout: 1000'
        $b | Should -Match '\\uFEFF'
        $b | Should -Not -Match 'JSON\.parse'
    }

    It 'acota la evaluación: un ecosystem que no termina no retiene el bloqueo de la app' {
        Get-EcosystemCwdBlock 'Install-NodeApi.sh' | Should -Match 'timeout 30'
    }

    It 'sale con 7 si una app no tiene el cwd en current y con 8 si no se pudo evaluar' {
        $b = Get-EcosystemCwdBlock 'Install-NodeApi.sh'
        $b | Should -Match 'MACSS_ECO_RC=7'
        $b | Should -Match 'MACSS_ECO_RC=8'
    }

    It 'el mensaje da las dos correcciones: cwd en current, o runtime.processes' {
        $b = Get-EcosystemCwdBlock 'Install-NodeApi.sh'
        $b | Should -Match 'declare cwd: ''\$current'''
        $b | Should -Match 'runtime\.processes'
    }

    It 'en modo warn avisa y no se niega' {
        Get-EcosystemCwdBlock 'Install-NodeApi.sh' | Should -Match '(?s)"\$mode" = "warn".{0,300}return 0'
    }
}

Describe 'Install-NodeApi.sh se niega antes de mover current' {

    BeforeAll {
        $script:Install = (Get-Content -LiteralPath (Join-Path $script:ScriptsDir 'Install-NodeApi.sh') -Raw) -replace "`r`n", "`n"
    }

    It 'revisa el ecosystem del release contra current antes del rename que mueve current' {
        $check = $script:Install.IndexOf('macss_ecosystem_cwd "$RELEASE_DIR" "$CURRENT_LINK"')
        $move = $script:Install.IndexOf('mv -T "$CURRENT_LINK.tmp-$$" "$CURRENT_LINK"')
        $check | Should -BeGreaterThan 0
        $check | Should -BeLessThan $move
    }

    It 'solo con systemd se salta la revisión (allí no se usa un ecosystem)' {
        $script:Install | Should -Match 'PROCESS_MANAGER="__PROCESS_MANAGER__"'
        $script:Install | Should -Match '(?s)if \[ "\$PROCESS_MANAGER" != "systemd" \]; then.{0,200}macss_ecosystem_cwd "\$RELEASE_DIR"'
    }

    It 'sale con el código de la revisión (7 u 8)' {
        $script:Install | Should -Match '(?s)macss_ecosystem_cwd "\$RELEASE_DIR" "\$CURRENT_LINK" \|\| ECO_RC=\$\?.{0,500}exit "\$ECO_RC"'
    }
}

Describe 'Manage-NodeProcess.sh se niega antes de pm2 delete' {

    BeforeAll {
        $script:Manage = (Get-Content -LiteralPath (Join-Path $script:ScriptsDir 'Manage-NodeProcess.sh') -Raw) -replace "`r`n", "`n"
    }

    It 'revisa el ecosystem de current antes de borrar los procesos que corren' {
        $check = $script:Manage.IndexOf('macss_ecosystem_cwd "$WORKING_DIR" "$WORKING_DIR" "$ECO_CHECK"')
        $delete = $script:Manage.IndexOf('pm2 delete "$ECOSYSTEM_FILE"')
        $check | Should -BeGreaterThan 0
        $check | Should -BeLessThan $delete
    }

    It 'el modo sale de __ECOSYSTEM_CHECK__; sin reemplazar, se niega' {
        $script:Manage | Should -Match 'ECO_CHECK="__ECOSYSTEM_CHECK__"'
        $script:Manage | Should -Match 'case "\$ECO_CHECK" in warn\) ;; \*\) ECO_CHECK="enforce";; esac'
    }

    It 'ya no arranca primero y avisa después' {
        $script:Manage | Should -Not -MatchExactly 'PINNED='
        $script:Manage | Should -Not -Match 'AVISO: pm2 registro'
    }
}

Describe 'ReleaseCheck-NodeApi.sh: el plan y el cambio de un rollback' {

    BeforeAll {
        $script:Check = (Get-Content -LiteralPath (Join-Path $script:ScriptsDir 'ReleaseCheck-NodeApi.sh') -Raw) -replace "`r`n", "`n"
    }

    It 'el plan recibe el veredicto del ecosystem del destino del rollback' {
        $script:Check | Should -Match "printf 'DETAIL:%s\\tecocwd\\t%s\\n'"
        $script:Check | Should -Match "printf 'DETAIL:%s\\tecocwdwhy\\t%s\\n'"
    }

    It 'solo evalúa el ecosystem del destino (__ECOSYSTEM_ROLLBACK_TO__, también previous), no el de cada release' {
        $script:Check | Should -Match 'MACSS_ECOSYSTEM_ROLLBACK_TO="__ECOSYSTEM_ROLLBACK_TO__"'
        $script:Check | Should -Match 'case "\$MACSS_ECOSYSTEM_ROLLBACK_TO" in __\*__\) MACSS_ECOSYSTEM_ROLLBACK_TO="";; esac'
        $details = [regex]::Match($script:Check, '(?s)macss_release_details\(\) \{.*?\n\}').Value
        $details | Should -Match '(?s)if \[ -n "\$dest" \] && \[ "\$r" = "\$dest" \].{0,200}macss_ecosystem_eval'
        $details | Should -Match 'macss_history_previous'
    }

    It 'en el cambio de un rollback (__ECOSYSTEM_CWD__=1), un destino que no pasa no está completo' {
        $script:Check | Should -Match 'MACSS_ECOSYSTEM_CWD="__ECOSYSTEM_CWD__"'
        $script:Check | Should -Match '(?s)if \[ "\$MACSS_ECOSYSTEM_CWD" = "1" \].{0,400}RC_PROBLEM='
    }
}

Describe 'Get-NodeApiEcosystemCheck (plan y -Apply, antes de armar o subir)' {

    BeforeAll {
        $script:Repos = [System.Collections.Generic.List[string]]::new()
        function Invoke-Check([string]$Repo, [hashtable]$Config = @{ runtime = @{ processManager = 'pm2' } }, [string]$Pm = 'pm2') {
            Get-NodeApiEcosystemCheck -ProjectRoot $Repo -PublishConfig $Config -ProcessManager $Pm `
                -AppName 'demo' -Entrypoint 'server.js' -Current $script:Current
        }
    }

    AfterAll {
        foreach ($r in $script:Repos) { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'systemd: no se usa ecosystem, no hay nada que revisar' {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = '{"apps":[{"name":"demo"}]}' }; $script:Repos.Add($repo)
        (Invoke-Check $repo -Pm 'systemd').Level | Should -Be 'none'
    }

    It 'pm2 sin ecosystem: el camino directo (pm2 start --cwd current), nada que revisar' {
        $repo = New-EcoRepo @{}; $script:Repos.Add($repo)
        (Invoke-Check $repo).Level | Should -Be 'none'
    }

    It 'generado desde runtime.processes: ok, cada app recibe cwd en current' {
        $repo = New-EcoRepo @{ 'ecosystem.config.js' = 'module.exports = { apps: [{ name: "demo" }] };' }; $script:Repos.Add($repo)
        $cfg = @{ runtime = @{ processManager = 'pm2'; processes = @(@{ name = 'api'; script = 'server.js' }, @{ name = 'worker'; script = 'worker.js'; cwd = 'jobs' }) } }
        $r = Invoke-Check $repo -Config $cfg
        $r.Level | Should -Be 'ok'
        $r.Text | Should -Match 'generado'
    }

    It 'generado con un cwd absoluto fuera de current: error, antes de subir nada' {
        $repo = New-EcoRepo @{}; $script:Repos.Add($repo)
        $cfg = @{ runtime = @{ processManager = 'pm2'; processes = @(@{ name = 'api'; script = 'server.js'; cwd = '/srv/other' }) } }
        $r = Invoke-Check $repo -Config $cfg
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'api'
        $r.Text | Should -Match '/srv/other'
    }

    It 'un .json a mano en HEAD sin cwd: error que nombra la app y las dos correcciones' {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current"},{"name":"worker","script":"worker.js"}]}' }; $script:Repos.Add($repo)
        $r = Invoke-Check $repo
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'ecosystem\.config\.json'
        $r.Text | Should -Match 'worker \(sin cwd\)'
        $r.Text | Should -Not -Match 'api \('
        $r.Text | Should -Match "cwd: '/opt/app/demo/current'"
        $r.Text | Should -Match 'runtime\.processes'
    }

    It 'un .json a mano con el script absoluto en releases: error que lo nombra' {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = '{"apps":[{"name":"api","cwd":"/opt/app/demo/current","script":"/opt/app/demo/releases/v1/server.js"}]}' }; $script:Repos.Add($repo)
        $r = Invoke-Check $repo
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'api \(script "/opt/app/demo/releases/v1/server\.js" dentro de releases/\)'
    }

    It 'un .json a mano en HEAD con cwd en current: ok' {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current"}]}' }; $script:Repos.Add($repo)
        (Invoke-Check $repo).Level | Should -Be 'ok'
    }

    It 'un .json con BOM: se lee igual, como en pm2' {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current"}]}' } -Bom; $script:Repos.Add($repo)
        (Invoke-Check $repo).Level | Should -Be 'ok'
    }

    It 'un .json que termina en un comentario // sin salto de línea: error, pm2 no podría evaluarlo' {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = '{"apps":[{"name":"api","script":"server.js","cwd":"/opt/app/demo/current"}]} // fin' }; $script:Repos.Add($repo)
        $r = Invoke-Check $repo
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match '//'
    }

    It 'Get-GitHeadFileText termina también sin consola (desde un job), con el salto de línea final' {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = "{}`n" }; $script:Repos.Add($repo)
        $file = (Resolve-Path "$PSScriptRoot/../Private/Pm2EcosystemCwd.ps1").Path
        $job = Start-Job { param($f, $r) . $f; Get-GitHeadFileText -ProjectRoot $r -Path 'ecosystem.config.json' } -ArgumentList $file, $repo
        try {
            Wait-Job $job -Timeout 30 | Should -Not -BeNullOrEmpty
            Receive-Job $job | Should -BeExactly "{}`n"
        } finally { Remove-Job $job -Force }
    }

    It 'Get-GitHeadFileText con -ProjectRoot terminado en \ (un proyecto en la raíz de una unidad)' -Skip:(-not $IsWindows) {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = "{}`n" }; $script:Repos.Add($repo)
        Get-GitHeadFileText -ProjectRoot "$repo\" -Path 'ecosystem.config.json' | Should -BeExactly "{}`n"
    }

    It 'el mismo .json con el salto de línea final: ok (se lee de HEAD tal cual, byte a byte)' {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = "{`"apps`":[{`"name`":`"api`",`"script`":`"server.js`",`"cwd`":`"/opt/app/demo/current`"}]} // fin`n" }; $script:Repos.Add($repo)
        (Invoke-Check $repo).Level | Should -Be 'ok'
    }

    It 'un .json con una app sin script: error, pm2 no podría arrancarla' {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = '{"apps":[{"name":"api","cwd":"/opt/app/demo/current"}]}' }; $script:Repos.Add($repo)
        $r = Invoke-Check $repo
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'script'
    }

    It 'un .json que no se puede leer como datos: lo evalúa el servidor, como pm2 (no se adivina aquí)' {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = '{"apps":[{"name":"api","script":"s.js","cwd":"/opt/app/demo" + "/current"}]}' }; $script:Repos.Add($repo)
        $r = Invoke-Check $repo
        $r.Level | Should -Be 'info'
        $r.Text | Should -Match 'servidor'
    }

    It 'un .js o .cjs es código: no se corre aquí, el plan dice que el servidor lo revisa antes de mover current' {
        $repo = New-EcoRepo @{ 'ecosystem.config.cjs' = 'module.exports = { apps: [{ name: "api" }] };' }; $script:Repos.Add($repo)
        $r = Invoke-Check $repo
        $r.Level | Should -Be 'info'
        $r.Text | Should -Match 'ecosystem\.config\.cjs'
        $r.Text | Should -Match 'servidor'
        $r.Text | Should -Match 'current'
    }

    It 'el .json gana sobre un .js, como en el servidor' {
        $repo = New-EcoRepo @{ 'ecosystem.config.json' = '{"apps":[{"name":"api","script":"s.js"}]}'; 'ecosystem.config.js' = 'module.exports = {};' }; $script:Repos.Add($repo)
        (Invoke-Check $repo).Level | Should -Be 'error'
    }

    It 'solo cuenta lo que tiene HEAD: un ecosystem sin commitear no viaja' {
        $repo = New-EcoRepo @{} -Untracked @{ 'ecosystem.config.json' = '{"apps":[{"name":"api"}]}' }; $script:Repos.Add($repo)
        (Invoke-Check $repo).Level | Should -Be 'none'
    }
}

Describe 'New-Pm2EcosystemJson: un cwd absoluto fuera de -WorkingDir no se genera' {

    It 'un cwd absoluto dentro de current se respeta' {
        $json = New-Pm2EcosystemJson -AppName 'api' -Entrypoint 'server.js' -WorkingDir '/opt/app/api/current' `
            -Processes @( @{ name = 'worker'; script = 'w.js'; cwd = '/opt/app/api/current/jobs' } )
        ($json | ConvertFrom-Json).apps[0].cwd | Should -Be '/opt/app/api/current/jobs'
    }

    It 'un cwd absoluto fuera de current es un error que nombra el proceso' {
        { New-Pm2EcosystemJson -AppName 'api' -Entrypoint 'server.js' -WorkingDir '/opt/app/api/current' `
            -Processes @( @{ name = 'worker'; script = 'w.js'; cwd = '/srv/shared/worker' } ) } |
            Should -Throw -ExpectedMessage "*worker*/srv/shared/worker*/opt/app/api/current*"
    }
}

Describe 'El rollback: el plan bloquea un destino anclado y la vuelta nunca se niega' {

    BeforeAll {
        $script:Cfg = [pscustomobject]@{
            Name = 'api'; Entrypoint = 'server.js'; ProcessManager = 'pm2'; UseSudo = $false
            HealthRetries = 5; HealthInterval = 2; BasePath = '/api/v1'
        }
        function New-List([hashtable]$Target) {
            $lines = @(
                'APPDIR:/opt/app/api', 'CURRENT:v2', 'PREVIOUS:v1', 'HISTORY:2'
                "REL:v1`t2026-12-21T10:00:00Z`thistory`t100`t1.0.1`tok"
                "REL:v2`t2026-12-22T10:00:00Z`thistory`t100`t1.0.2`tok"
                "DETAIL:v2`tenv`tfile", "DETAIL:v2`tport`t3000", "DETAIL:v2`tecosystem`tecosystem.config.js"
                "DETAIL:v1`tenv`tfile", "DETAIL:v1`tport`t3000", "DETAIL:v1`tecosystem`tecosystem.config.js"
            )
            foreach ($k in $Target.Keys) { $lines += "DETAIL:v1`t$k`t$($Target[$k])" }
            ConvertFrom-ReleaseListOutput -Lines $lines
        }
        $script:Ctx = @{
            Config = $script:Cfg; AppDir = '/opt/app/api'
            Ssh = [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' }
        }
        $script:Info = [pscustomobject]@{ Details = @{ port = '3000' } }
    }

    It 'un destino cuyo ecosystem no pasa la revisión es un bloqueante que nombra las apps' {
        $d = Get-NodeApiRollbackDetails -List (New-List @{ ecocwd = '7'; ecocwdwhy = 'api: sin cwd' }) -Target 'v1' -Config $script:Cfg
        $d.Notes['Ecosystem'].Level | Should -Be 'error'
        $d.Notes['Ecosystem'].Text | Should -Match 'ecosystem\.config\.js'
        $d.Notes['Ecosystem'].Text | Should -Match 'api: sin cwd'
        @(Get-DeployPlanBlocker -Plan ([pscustomobject]@{ Sections = [ordered]@{ C = $d.Notes } })).Count | Should -BeGreaterThan 0
    }

    It 'un destino cuyo ecosystem no se pudo evaluar también bloquea' {
        $d = Get-NodeApiRollbackDetails -List (New-List @{ ecocwd = '8'; ecocwdwhy = 'boom' }) -Target 'v1' -Config $script:Cfg
        $d.Notes['Ecosystem'].Level | Should -Be 'error'
        $d.Notes['Ecosystem'].Text | Should -Match 'boom'
    }

    It 'un destino que pasa no agrega la fila' {
        $d = Get-NodeApiRollbackDetails -List (New-List @{}) -Target 'v1' -Config $script:Cfg
        $d.Notes.Contains('Ecosystem') | Should -BeFalse
    }

    It 'el cambio vuelve a revisarlo en el servidor, bajo el bloqueo' {
        $d = Get-NodeApiRollbackDetails -List (New-List @{}) -Target 'v1' -Config $script:Cfg
        $d.SwitchPlaceholders['__ECOSYSTEM_CWD__'] | Should -Be '1'
    }

    It 'New-NodeProcessScript: se niega por defecto, y solo avisa con -EcosystemCheck warn' {
        $enforce = New-NodeProcessScript -AppDir '/opt/app/api' -Name 'api' -ProcessManager 'pm2' -Entrypoint 'server.js' -Port '3000' -User 'deploy'
        $enforce | Should -Match 'ECO_CHECK="enforce"'
        $warn = New-NodeProcessScript -AppDir '/opt/app/api' -Name 'api' -ProcessManager 'pm2' -Entrypoint 'server.js' -Port '3000' -User 'deploy' -EcosystemCheck warn
        $warn | Should -Match 'ECO_CHECK="warn"'
    }

    It 'Invoke-NodeApiActivation: <Code> dice que pm2 no se tocó y por qué' -ForEach @(
        @{ Code = 7; Why = 'no declara un cwd dentro de current' }
        @{ Code = 8; Why = 'no se pudo evaluar' }
    ) {
        $script:code = $Code
        Mock Invoke-RemoteScript { $script:code }
        $r = Invoke-NodeApiActivation -Release 'v1' -Info $script:Info -Context $script:Ctx 6>$null
        $r.Level | Should -Be 'error'
        $r.Text | Should -Match 'pm2 no se tocó'
        $r.Text | Should -Match $Why
    }

    It 'Invoke-NodeApiActivation -Revert: la vuelta arranca el release de origen aunque esté anclado' {
        Mock Invoke-RemoteScript { 1 }
        $null = Invoke-NodeApiActivation -Release 'v2' -Info $script:Info -Context $script:Ctx -Revert 6>$null
        Should -Invoke Invoke-RemoteScript -ParameterFilter { $ScriptContent -match 'ECO_CHECK="warn"' } -Times 1 -Exactly
    }

    It 'el listado del rollback pide evaluar solo el destino, y solo con pm2: <Pm> <Mode> <To>' -ForEach @(
        @{ Pm = 'pm2'; Mode = 'RollbackPlan'; To = 'v1'; Expected = 'v1' }
        @{ Pm = 'pm2'; Mode = 'RollbackApply'; To = 'previous'; Expected = 'previous' }
        @{ Pm = 'pm2'; Mode = 'RollbackPlan'; To = ' Previous '; Expected = 'previous' }
        @{ Pm = 'pm2'; Mode = 'ShowReleases'; To = ''; Expected = '' }
        @{ Pm = 'systemd'; Mode = 'RollbackPlan'; To = 'v1'; Expected = '' }
        @{ Pm = 'pm2'; Mode = 'RollbackPlan'; To = 'v1"; rm -rf /'; Expected = '' }
    ) {
        foreach ($f in 'Resolve-DeployTargetFromEnv', 'Read-SSHConfig') {
            if (-not (Get-Command $f -ErrorAction SilentlyContinue)) { Set-Item "function:global:$f" { } }
        }
        $script:pm = $Pm
        Mock Resolve-NodeApiReleaseConfig { [pscustomobject]@{ Name = 'api'; ProcessManager = $script:pm; Entrypoint = 'server.js'; UseSudo = $false } }
        Mock Resolve-DeployTargetFromEnv { 'srv' }
        Mock Read-SSHConfig { [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' } }
        Mock Invoke-ReleaseCommand { $script:cp = $CheckPlaceholders }
        Invoke-NodeApiReleaseCommand -Mode $Mode -ProjectRoot 'x' -EnvFile '.env' -RollbackTo $To
        "$($script:cp['__ECOSYSTEM_ROLLBACK_TO__'])" | Should -BeExactly $Expected
    }

    It 'el rollback usa -Revert en la vuelta y no en el cambio' {
        $src = Get-Content -LiteralPath "$PSScriptRoot/../Private/NodeApiReleases.ps1" -Raw
        $src | Should -Match '-AfterSwitch \$activate -AfterRevert \$revert'
        $src | Should -Match '(?s)\$revert = \{.{0,200}Invoke-NodeApiActivation .{0,120}-Revert'
    }
}

Describe 'Los cmdlets conectan la revisión' {

    BeforeAll {
        $script:Cmdlet = Get-Content -LiteralPath "$PSScriptRoot/../Functions/Publish-NodeApi.ps1" -Raw
        $script:Dart = Get-Content -LiteralPath "$PSScriptRoot/../Functions/Publish-DartApi.ps1" -Raw
    }

    It 'el plan muestra la fila Ecosystem y un bloqueante' {
        $script:Cmdlet | Should -Match '(?s)''Plan'' \{.*Get-NodeApiEcosystemCheck.*Ecosystem:'
    }

    It '-Apply se niega antes de confirmar, armar o subir' {
        $apply = [regex]::Match($script:Cmdlet, "(?s)'Apply' \{.*?Confirm-MacssChange").Value
        $apply | Should -Match 'Get-NodeApiEcosystemCheck'
        $apply | Should -Match "ecoCheck\.Level -eq 'error'"
    }

    It '<Name> le pasa el process manager a Install-NodeApi.sh y explica los códigos 7 y 8' -ForEach @(
        @{ Name = 'Publish-NodeApi'; File = 'Publish-NodeApi.ps1' }
        @{ Name = 'Publish-DartApi'; File = 'Publish-DartApi.ps1' }
    ) {
        $src = Get-Content -LiteralPath "$PSScriptRoot/../Functions/$File" -Raw
        $src | Should -Match "'__PROCESS_MANAGER__'\s*=\s*\`$processManager"
        $src | Should -Match '\$exitCode -eq 7'
        $src | Should -Match '\$exitCode -eq 8'
        # Manage-NodeProcess.sh también sale con 7 u 8 sin tocar pm2.
        $src | Should -Match '(?s)Configuración de .{0,400}pm2 no se tocó'
    }
}
