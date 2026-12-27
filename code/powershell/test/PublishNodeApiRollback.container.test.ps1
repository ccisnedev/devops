<#
.SYNOPSIS
Publish-NodeApi -ShowReleases y -RollbackTo de punta a punta (ADR 0026, ADR 0027): el cmdlet real
contra un contenedor con sshd, node y pm2, desplegando como un usuario sin sudo.

.DESCRIPTION
La API declara health.releaseField (release, leído del RELEASE junto a su server.js): salvo donde
se dice, la verificación prueba qué código responde.

  A. Dos despliegues dejan el historial y -ShowReleases marca current y previous, con la ayuda;
     cada despliegue verifica que responde su release.
  B. -RollbackTo sin -Plan ni -Apply solo muestra el plan: claves del .env por nombre (nunca
     valores), puerto, lo que no vuelve y la identidad que se exige; sin health.releaseField, un
     aviso de que no prueba qué código responde (también en el plan del despliegue).
  C. -RollbackTo previous -Apply: healthcheck en verde, el proceso vivo corre desde el release
     destino y el historial lo registra.
  D. Repetir -RollbackTo previous deshace el rollback.
  E. El release activo como destino no hace nada.
  F. Un destino inexistente o incompleto falla sin mover current.
  G. Con otra operación en curso (bloqueo) falla sin mover current y dice a qué apunta.
  H. Un destino que no arranca: vuelta automática al release en que estaba, reiniciado y verificado.
  I. Un proceso que sigue corriendo desde otro release es un fallo aunque el healthcheck esté en
     verde: vuelta automática.
  J. Un proceso cuyo directorio es el del destino pero cuyo script es de otro release también es
     un fallo, con health.releaseField (responde otro release) y sin él (el script): vuelta
     automática.
  K. Si el destino pierde PORT, o lo cambia, entre el plan y el cambio, el servidor se niega a
     mover current y no escribe el historial.
  L. Si current cambia entre el plan y el cambio, el error dice a qué apunta ahora.
  M. Un .env enlazado: a un archivo del propio release es su .env (se comparan claves), a
     shared/.env es el compartido y a otro sitio se nombra con su ruta, como aviso, también si
     los dos releases enlazan al mismo archivo.
  O. Un arranque con código en línea: el ecosystem del destino con --eval en interpreter_args es
     un fallo aunque el directorio, el script y el healthcheck (con su release) estén bien.
  T. Arranques que cargan el código de otro release y que antes daban un verde (ruta léxica
     current/.., URL file: con %2B, --env-file con NODE_OPTIONS, NODE_OPTIONS en env, un
     intérprete bash): con health.releaseField responde el otro release, y es un fallo con el
     esperado y el recibido; una marca en /dev/shm prueba aparte que ese código corrió.
  U. Un proceso por un alias fuera de la app (-> releases/<origen>) es un fallo, con y sin
     health.releaseField (H5).
  V. Otro proceso atiende el puerto del healthcheck: fallo con y sin health.releaseField (H6).
  W. Arranques legítimos (--max-old-space-size, --enable-source-maps, --inspect, -r de un archivo
     propio, modo cluster con node_args): el rollback verifica.
  X. Un despliegue cuyo código responde otro release falla y lo dice.
  P. Con un espacio o una comilla en el nombre del release de origen, los comandos manuales del
     error se pegan tal cual en PowerShell y dejan ese release sirviendo.
  Q. Si otra operación mueve current antes de la vuelta automática, el error dice a qué apunta.
  R. Si la vuelta automática no puede mover current (el release de origen quedó incompleto u
     otra operación tiene el bloqueo), el error dice a qué apunta, según el servidor.
  S. Un sondeo de procesos que termina con un código distinto de 0, o sin su marca de fin, es un
     fallo aunque lo que imprimió diga que todo está bien: vuelta automática.
  N. Con systemd, el sondeo de procesos lee el directorio y el script del MainPID por separado, y
     quién atiende el puerto.

Los casos K, L, Q, R y V ocurren dentro de un mismo -Apply: Invoke-RemoteScript del módulo se
envuelve para correr un paso en el servidor justo antes de Switch-Release.sh, o del healthcheck,
como lo haría otra persona.

El empaquetado (build:false) corre en WSL, como en un despliegue real desde Windows.
Opt-in: no lo recoge la corrida Pester de CI (igual que los *.container.test.*).

.NOTES
Requiere: docker, ssh, scp, ssh-keygen, git, npm y WSL con node/npm. Usa el puerto host 22026.
#>
[CmdletBinding()]
param([int]$SshHostPort = 22026)

$ErrorActionPreference = 'Stop'
$CONTAINER = 'macss-nodeapi-rollback-test'
$IMG = 'node:22-bookworm-slim'
$APP = 'demo'
$PORT = 3100
$HOSTKEY = "[127.0.0.1]:$SshHostPort"
$workDir = Join-Path ([IO.Path]::GetTempPath()) "nodeapi-rb-$([guid]::NewGuid().ToString('N').Substring(0,8))"
$keyPath = Join-Path $workDir 'id_ed25519'
$project = Join-Path $workDir 'api'
$script:failures = 0
$userProfilePrevio = $env:USERPROFILE

function Fail($msg) { Write-Host "  FAIL: $msg" -ForegroundColor Red; $script:failures++ }
function Pass($msg) { Write-Host "  ok: $msg" -ForegroundColor Green }
function Check([bool]$cond, [string]$what) { if ($cond) { Pass $what } else { Fail $what } }

# -Vars pasa valores como variables de entorno: un nombre con espacios o comillas no se cita.
function Invoke-InContainer([string]$Script, [switch]$AsDeploy, [hashtable]$Vars = @{}) {
    $lf = ($Script -replace "`r`n", "`n") -replace "`r", "`n"
    $envArgs = @($Vars.Keys | ForEach-Object { '-e'; "$_=$($Vars[$_])" })
    $out = if ($AsDeploy) { docker exec -u deploy -e HOME=/home/deploy @envArgs $CONTAINER bash -c $lf } else { docker exec @envArgs $CONTAINER bash -c $lf }
    if ($LASTEXITCODE -ne 0) { throw "docker exec falló (exit $LASTEXITCODE): $lf" }
    return $out
}

foreach ($tool in 'docker', 'ssh', 'scp', 'ssh-keygen', 'git', 'npm', 'wsl') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Falta '$tool' en el PATH." }
}

try {
    New-Item -ItemType Directory -Path $workDir -Force | Out-Null

    # ── Servidor: sshd + node + pm2, despliegue sin sudo ───────────────────
    docker rm -f $CONTAINER 2>$null | Out-Null
    Write-Host "==> Arrancando servidor ($IMG) en 127.0.0.1:$SshHostPort..." -ForegroundColor Cyan
    docker run -d --name $CONTAINER -p "${SshHostPort}:22" $IMG sleep infinity | Out-Null
    Invoke-InContainer 'apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server curl procps >/dev/null && npm install -g pm2 >/dev/null 2>&1' | Out-Null
    Invoke-InContainer @"
mkdir -p /run/sshd
useradd -m -s /bin/bash deploy
mkdir -p /home/deploy/.ssh && chmod 700 /home/deploy/.ssh
install -d -o deploy -g deploy -m 755 /opt/app /opt/app/$APP
"@ | Out-Null

    & ssh-keygen -t ed25519 -N '' -f $keyPath -q
    docker cp "$keyPath.pub" "${CONTAINER}:/home/deploy/.ssh/authorized_keys" | Out-Null
    Invoke-InContainer 'chmod 600 /home/deploy/.ssh/authorized_keys && chown -R deploy:deploy /home/deploy/.ssh' | Out-Null
    docker exec -d $CONTAINER /usr/sbin/sshd -D
    Start-Sleep -Seconds 2
    $hostPub = (docker exec $CONTAINER cat /etc/ssh/ssh_host_ed25519_key.pub) -split '\s+'
    $knownHosts = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.ssh/known_hosts'
    New-Item -ItemType Directory -Path (Split-Path $knownHosts) -Force | Out-Null
    Add-Content -Path $knownHosts -Value "$HOSTKEY $($hostPub[0]) $($hostPub[1])"
    $hello = & ssh -i $keyPath -p $SshHostPort -o BatchMode=yes deploy@127.0.0.1 'echo READY' 2>&1
    if ($hello -notmatch 'READY') { throw "SSH al contenedor no funciona: $hello" }

    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    # El instante entre el sondeo del plan y Switch-Release.sh del mismo -Apply: si hay un paso en
    # $global:MacssBeforeSwitch, corre una vez justo antes del cambio; el script real corre igual.
    $global:MacssBeforeSwitch = $null
    & (Get-Module macss-devops) {
        $script:MacssRealInvokeRemoteScript = ${function:Invoke-RemoteScript}
        Set-Item -Path function:script:Invoke-RemoteScript -Value {
            [CmdletBinding()]
            param([string]$ScriptContent, [string]$User, [string]$IP, [int]$Port, [string]$KeyPath, [string]$ScriptPrefix = 'psdevops_remote_')
            $step = $global:MacssBeforeSwitch
            if ($step -and $ScriptPrefix -like 'psdevops_switch_*') { $global:MacssBeforeSwitch = $null; & $step }
            & $script:MacssRealInvokeRemoteScript @PSBoundParameters
        }
        # Igual con el sondeo de procesos: si hay líneas en $global:MacssProbeTail, el siguiente
        # Test-NodeProcessRelease.sh las corre al final (antes de su 'exit 0'), una vez. Y con el
        # healthcheck: un paso en $global:MacssBeforeHealth corre una vez justo antes.
        $script:MacssRealInvokeRemoteScriptCapture = ${function:Invoke-RemoteScriptCapture}
        Set-Item -Path function:script:Invoke-RemoteScriptCapture -Value {
            [CmdletBinding()]
            param([string]$ScriptContent, [string]$User, [string]$IP, [int]$Port, [string]$KeyPath,
                [string]$ScriptPrefix = 'psdevops_probe_', [switch]$WithExitCode)
            $tail = $global:MacssProbeTail
            if ($tail -and $ScriptPrefix -like 'psdevops_procs_*') {
                $global:MacssProbeTail = $null
                $PSBoundParameters['ScriptContent'] = ($ScriptContent -replace '(?s)\nexit 0\s*$', "`n$tail`nexit 0`n")
            }
            $hstep = $global:MacssBeforeHealth
            if ($hstep -and $ScriptPrefix -like 'psdevops_health_*') { $global:MacssBeforeHealth = $null; & $hstep }
            & $script:MacssRealInvokeRemoteScriptCapture @PSBoundParameters
        }
    }
    $global:MacssProbeTail = $null
    $global:MacssBeforeHealth = $null

    # ── Proyecto: una API sin build que dice qué release corre ──────────────
    # Lee su .env como lo haría dotenv (pm2 con ecosystem no lo carga) y no pisa un PORT ya puesto.
    New-Item -ItemType Directory -Path $project, (Join-Path $project 'lib') | Out-Null
    Set-Content (Join-Path $project 'server.js') @(
        'const http = require("http"), fs = require("fs");'
        'const env = {};'
        'try { for (const l of fs.readFileSync(".env", "utf8").split(/\r?\n/)) { const m = l.match(/^\s*([A-Za-z_]\w*)\s*=\s*(.*)$/); if (m) env[m[1]] = m[2]; } } catch (e) {}'
        'const port = process.env.PORT || env.PORT || 8080;'
        'const release = (fs.readFileSync(__dirname + "/RELEASE", "utf8").match(/^release=(.*)$/m) || [])[1];'
        'http.createServer((req, res) => {'
        '  if (req.url === "/health") { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify({ status: "ok", release })); return; }'
        '  res.writeHead(404); res.end();'
        '}).listen(port);'
    )
    # npm ci no crea node_modules sin dependencias, y el empaquetado lo exige: una local basta.
    Set-Content (Join-Path $project 'lib/package.json') '{"name":"demo-lib","version":"1.0.0"}'
    Set-Content (Join-Path $project 'package.json') "{`"name`":`"$APP`",`"version`":`"1.0.0`",`"dependencies`":{`"demo-lib`":`"file:./lib`"}}"
    Push-Location $project
    try { & npm install --package-lock-only --silent 2>&1 | Out-Null } finally { Pop-Location }
    if (-not (Test-Path (Join-Path $project 'package-lock.json'))) { throw 'No se generó package-lock.json.' }
    Set-Content (Join-Path $project '.gitignore') @('.env', '.env.*', 'node_modules/', '.macss/')
    # Con health.releaseField, o sin él: el rollback lee publish.yaml del proyecto, no del servidor.
    function Set-Identity([bool]$On) {
        Set-Content (Join-Path $project 'publish.yaml') (@(
            'runtime:'
            '  processManager: pm2'
            '  build: false'
            '  entrypoint: server.js'
            '  env:'
            '    NODE_ENV: production'
            'health:'
            '  retries: 4'
            '  interval: 1'
        ) + @(if ($On) { '  releaseField: release' }))
    }
    Set-Identity $true
    Set-Content (Join-Path $project '.env') @('MACSS_DEPLOY_SSH_ALIAS=contenedor', "PORT=$PORT", 'DB_HOST=db.example.test')
    git -C $project init -q
    git -C $project add -A
    git -C $project -c user.email=t@example.test -c user.name=t commit -q -m init

    function Commit([string]$msg) {
        Add-Content (Join-Path $project 'server.js') "// $msg"
        git -C $project -c user.email=t@example.test -c user.name=t commit -q -am $msg
        return "v1.0.0+$((git -C $project rev-parse --short HEAD).Trim())"
    }
    function Current { (Invoke-InContainer "basename `"`$(readlink /opt/app/$APP/current)`"") }
    function Served { (Invoke-InContainer "curl -s http://127.0.0.1:$PORT/health") }
    # No "History": es un alias de Get-History y le gana a la función.
    function Get-ServerHistory { @(Invoke-InContainer "cat /opt/app/$APP/.macss/history") }
    # Desde qué release corre el proceso vivo, leído aparte del cmdlet.
    function Get-LiveRelease([string]$Name = $APP) {
        (Invoke-InContainer -AsDeploy "pid=`$(pm2 pid $Name); basename `"`$(readlink -f /proc/`$pid/cwd)`"")
    }
    function Invoke-Rollback([string]$To) {
        $err = $null
        try { Publish-NodeApi -RollbackTo $To -Apply -AutoApprove 6>$null | Out-Null } catch { $err = $_.Exception.Message }
        return $err
    }
    # Un rollback durante el cual, entre el plan y el cambio, pasa $Meanwhile en el servidor.
    function Invoke-RollbackRacing([string]$To, [scriptblock]$Meanwhile) {
        $global:MacssBeforeSwitch = $Meanwhile
        try { return (Invoke-Rollback $To) } finally { $global:MacssBeforeSwitch = $null }
    }

    # ── El ~/.ssh/config que lee el cmdlet, con el alias del contenedor ─────
    # El despliegue carga Read-SSHConfig en su propio ámbito, así que no se puede sustituir:
    # se cambia USERPROFILE (de ahí resuelve ~/.ssh/config) y se restaura en el finally.
    $homeFalso = Join-Path $workDir 'home'
    New-Item -ItemType Directory -Path (Join-Path $homeFalso '.ssh') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $homeFalso '.ssh/config') -Value @(
        'Host contenedor'
        '    HostName 127.0.0.1'
        '    User deploy'
        "    Port $SshHostPort"
        "    IdentityFile $keyPath"
    )
    $env:USERPROFILE = $homeFalso

    Push-Location $project
    try {
        # ── A. Dos despliegues, historial y listado ─────────────────────────
        Write-Host "==> A. Dos despliegues y -ShowReleases" -ForegroundColor Cyan
        $r1 = "v1.0.0+$((git -C $project rev-parse --short HEAD).Trim())"
        $deployOut = (Publish-NodeApi -Apply -AutoApprove 6>&1 | Out-String)
        Check ((Current) -eq $r1) "primer despliegue: current -> $r1"
        Check ($deployOut -match "Identidad:\s+el healthcheck tiene que responder release=$([regex]::Escape($r1)) \(health\.releaseField\)") 'el resumen del despliegue dice la identidad que exige'
        Check ($deployOut -match "/health responde con release=$([regex]::Escape($r1))") 'el despliegue verifica que responde su release'
        # El segundo release trae una clave más en su .env (el archivo no se versiona).
        Add-Content (Join-Path $project '.env') 'FEATURE_X=on'
        $r2 = Commit 'segundo'
        Publish-NodeApi -Apply -AutoApprove 6>$null | Out-Null
        Check ((Current) -eq $r2) "current -> $r2"
        Check ((Get-LiveRelease) -eq $r2) 'el proceso vivo corre desde r2'
        $h = Get-ServerHistory
        Check ($h.Count -eq 2) 'el historial tiene una línea por despliegue'
        Check ($h[0] -match "`tdeploy`t-`t$([regex]::Escape($r1))`t") 'primer despliegue: desde - hacia r1'
        Check ($h[1] -match "`tdeploy`t$([regex]::Escape($r1))`t$([regex]::Escape($r2))`t[^`t]+@") 'segundo: desde r1 hacia r2, con quién'
        Check ((Invoke-InContainer "test -f /opt/app/$APP/releases/$r1/ecosystem.config.json && echo si") -eq 'si') 'cada release trae su ecosystem.config.json'

        $show = (Publish-NodeApi -ShowReleases 6>&1 | Out-String)
        Check ($show -match "$([regex]::Escape($r2)).*← current") '-ShowReleases marca current'
        Check ($show -match "$([regex]::Escape($r1)).*← previous") '-ShowReleases marca previous en la tabla'
        Check ($show -match "previous: $([regex]::Escape($r1))") '-ShowReleases dice cuál es previous'
        Check ($show -match [regex]::Escape('Publish-NodeApi -EnvFile .env -RollbackTo previous -Plan')) '-ShowReleases da el comando de rollback'
        Check ((Current) -eq $r2) '-ShowReleases no cambió nada'

        # ── B. -RollbackTo sin modo: solo el plan ───────────────────────────
        Write-Host "==> B. -RollbackTo sin -Plan ni -Apply" -ForegroundColor Cyan
        $planOut = (Publish-NodeApi -RollbackTo previous 6>&1 | Out-String)
        Write-Host $planOut -ForegroundColor DarkGray
        Check ($planOut -match 'SOLO REPORTE') 'muestra el plan'
        Check ($planOut -match "Destino:.*$([regex]::Escape($r1)) \(previous\)") 'el plan resuelve previous'
        Check ($planOut -match 'Solo en actual:.*FEATURE_X') 'el plan nombra la clave que el destino no tiene'
        Check ($planOut -match "Puerto:.*$PORT \(el mismo\)") 'el plan muestra el puerto'
        Check ($planOut -match 'Base de datos:.*no vuelve') 'el plan avisa que la base de datos no vuelve'
        Check ($planOut -match 'Vuelve:.*su \.env y su ecosystem\.config\.json') 'el plan dice qué vuelve'
        Check ($planOut -notmatch 'db\.example\.test|=on') 'el plan no muestra ningún valor del .env'
        Check ($planOut -match "Identidad:.*el healthcheck tiene que responder release=$([regex]::Escape($r1)) \(health\.releaseField\)") 'el plan dice el release que tiene que responder'
        Check ($planOut -match "Healthcheck en http://127\.0\.0\.1:$PORT/health .*que tiene que responder release=$([regex]::Escape($r1))") 'y el paso del healthcheck también'
        Check ((Current) -eq $r2) 'el plan no movió current'

        # Sin health.releaseField: un aviso, sin bloquear, en el plan del rollback y en el del despliegue.
        Set-Identity $false
        $planRecs = @(Publish-NodeApi -RollbackTo previous 6>&1)
        $idRow = $planRecs | Where-Object { "$($_.MessageData)" -match '^\s*Identidad:' } | Select-Object -First 1
        Write-Host "    $($idRow.MessageData)" -ForegroundColor DarkGray
        Check ("$($idRow.MessageData)" -match 'sin health\.releaseField, la verificación solo detecta fallas operativas comunes y no prueba qué código responde') 'sin la clave, el plan lo avisa'
        Check ("$($idRow.MessageData.ForegroundColor)" -eq 'Yellow') 'como aviso'
        Check (($planRecs | Out-String) -match 'Para hacerlo:') 'sin bloquear'
        $deployPlan = (Publish-NodeApi -Plan 6>&1 | Out-String)
        Check ($deployPlan -match 'Identidad:\s+sin health\.releaseField') 'y el plan del despliegue también'
        Set-Identity $true
        $deployPlan = (Publish-NodeApi -Plan 6>&1 | Out-String)
        Check ($deployPlan -match "Healthcheck en .*que tiene que responder release=$([regex]::Escape($r2))") 'con la clave, el plan del despliegue exige el release que instala'

        # ── C. Rollback a previous ──────────────────────────────────────────
        Write-Host "==> C. -RollbackTo previous -Apply" -ForegroundColor Cyan
        $res = Publish-NodeApi -RollbackTo previous -Apply -AutoApprove 6>$null
        Check ((Current) -eq $r1) "current -> $r1"
        Check ((Served) -match [regex]::Escape("`"release`":`"$r1`"")) 'el healthcheck responde desde r1'
        Check ((Get-LiveRelease) -eq $r1) 'el proceso vivo corre desde releases/r1'
        Check ($res.Changed -and $res.Verified -and $res.From -eq $r2 -and $res.To -eq $r1) 'devuelve From/To/Changed/Verified'
        Check ((Get-ServerHistory)[-1] -match "`trollback`t$([regex]::Escape($r2))`t$([regex]::Escape($r1))`t") 'el historial registra el rollback'
        $show = (Publish-NodeApi -ShowReleases 6>&1 | Out-String)
        Check ($show -match "previous: $([regex]::Escape($r2))") 'después del rollback, previous es el release del que se salió'

        # ── D. Deshacer el rollback ─────────────────────────────────────────
        Write-Host "==> D. -RollbackTo previous otra vez" -ForegroundColor Cyan
        Publish-NodeApi -RollbackTo previous -Apply -AutoApprove 6>$null | Out-Null
        Check ((Current) -eq $r2) "current vuelve a $r2"
        Check ((Get-LiveRelease) -eq $r2) 'y el proceso vivo también'

        # ── E. El activo como destino ───────────────────────────────────────
        Write-Host "==> E. Destino = release activo" -ForegroundColor Cyan
        $res = Publish-NodeApi -RollbackTo $r2 -Apply -AutoApprove 6>$null
        Check (-not $res.Changed) 'no hace nada'
        Check ((Get-ServerHistory).Count -eq 4) 'no agrega línea al historial'

        # ── F. Destino inexistente o incompleto ─────────────────────────────
        Write-Host "==> F. Destino inexistente o incompleto" -ForegroundColor Cyan
        Check ((Invoke-Rollback 'v9.9.9+fff0000') -match 'no existe') 'un release inexistente falla'
        Invoke-InContainer "mv /opt/app/$APP/releases/$r1/RELEASE /tmp/RELEASE.bak" | Out-Null
        Check ((Invoke-Rollback $r1) -match 'incompleto: falta RELEASE') 'un release sin RELEASE falla'
        Invoke-InContainer "mv /tmp/RELEASE.bak /opt/app/$APP/releases/$r1/RELEASE && mv /opt/app/$APP/releases/$r1/server.js /tmp/server.bak" | Out-Null
        Check ((Invoke-Rollback $r1) -match 'incompleto: falta server\.js') 'un release sin el entrypoint falla'
        Invoke-InContainer "mv /tmp/server.bak /opt/app/$APP/releases/$r1/server.js" | Out-Null
        Check ((Current) -eq $r2) 'current no se movió'
        Check ((Get-ServerHistory).Count -eq 4) 'nada quedó en el historial'

        # ── G. Bloqueo ──────────────────────────────────────────────────────
        Write-Host "==> G. Otra operación en curso" -ForegroundColor Cyan
        docker exec -d -u deploy $CONTAINER flock /opt/app/$APP/.macss/lock sleep 30
        Start-Sleep -Seconds 1
        $err = Invoke-Rollback $r1
        Check ($err -match 'otra operación') 'falla con el bloqueo tomado'
        Check ($err -match "'current' apunta a $([regex]::Escape($r2)), según el servidor") 'y dice a qué apunta current, según el servidor'
        Check ((Current) -eq $r2) 'current no se movió'
        # Patrón anclado: ni el bash de este exec ni el 'sleep infinity' del contenedor.
        Invoke-InContainer 'pkill -f "^sleep 30$" || true' | Out-Null
        Start-Sleep -Seconds 1

        # ── H. El destino no arranca: vuelta automática ─────────────────────
        Write-Host "==> H. Un destino que no arranca" -ForegroundColor Cyan
        Invoke-InContainer "cp /opt/app/$APP/releases/$r1/server.js /tmp/server.ok && echo 'process.exit(1);' > /opt/app/$APP/releases/$r1/server.js" | Out-Null
        $err = Invoke-Rollback $r1
        Write-Host "    $err" -ForegroundColor DarkGray
        Check ($err -match "Se volvió a $([regex]::Escape($r2)).*reiniciado y verificado") 'reporta que volvió al release en que estaba, verificado'
        Check ((Current) -eq $r2) 'current quedó en r2'
        Check ((Get-LiveRelease) -eq $r2) 'el proceso vivo corre desde r2'
        Check ((Served) -match [regex]::Escape("`"release`":`"$r2`"")) 'y responde'
        Check ((Get-ServerHistory)[-1] -match "`trevert`t$([regex]::Escape($r1))`t$([regex]::Escape($r2))`t") 'el historial registra la vuelta como revert'
        Invoke-InContainer "cp /tmp/server.ok /opt/app/$APP/releases/$r1/server.js" | Out-Null

        # ── I. Un proceso que sigue en otro release ─────────────────────────
        Write-Host "==> I. Un proceso que sigue corriendo desde otro release" -ForegroundColor Cyan
        # Un proceso de la app que el ecosystem del destino no declara: pm2 no lo reinicia nunca.
        Invoke-InContainer -AsDeploy "cd /opt/app/$APP/releases/$r2 && PORT=3199 pm2 start /opt/app/$APP/releases/$r2/server.js --name $APP-stale --cwd /opt/app/$APP/releases/$r2 >/dev/null" | Out-Null
        $err = Invoke-Rollback $r1
        Write-Host "    $err" -ForegroundColor DarkGray
        Check ($err -match "$APP-stale \(pid \d+\) corre desde releases/$([regex]::Escape($r2))") 'nombra el proceso que sigue en el otro release'
        Check ($err -match "Se volvió a $([regex]::Escape($r2))") 'y vuelve al release en que estaba'
        Check ((Current) -eq $r2) 'current quedó en r2'
        Check ((Get-LiveRelease) -eq $r2) 'el proceso de la app corre desde r2'
        Invoke-InContainer -AsDeploy "pm2 delete $APP-stale >/dev/null" | Out-Null

        # Y sin el proceso de más, el mismo rollback pasa.
        Check ($null -eq (Invoke-Rollback $r1)) 'sin el proceso de más, el rollback a r1 verifica'
        Check ((Get-LiveRelease) -eq $r1) 'el proceso vivo corre desde r1'

        $rel = "/opt/app/$APP/releases"
        # Cada caso que sigue empieza en r1, aunque el anterior haya fallado.
        function Reset-ToR1 { if ((Current) -ne $r1) { $null = Invoke-Rollback $r1 } }

        # ── J. El script de otro release ────────────────────────────────────
        Write-Host "==> J. El ecosystem del destino ancla el script a otro release" -ForegroundColor Cyan
        # cwd en current (resuelve al destino) y el script fijado a releases/<r1>: el healthcheck
        # responde y el directorio del proceso es el del destino, pero el código que corre no.
        Reset-ToR1
        $eco = "$rel/$r2/ecosystem.config.json"
        Invoke-InContainer -AsDeploy @"
cp $eco /tmp/eco.bak
node -e 'const fs = require("fs"), [p, s] = process.argv.slice(1); const e = JSON.parse(fs.readFileSync(p)); e.apps[0].script = s; fs.writeFileSync(p, JSON.stringify(e));' $eco $rel/$r1/server.js
"@ | Out-Null
        $err = Invoke-Rollback $r2
        Write-Host "    $err" -ForegroundColor DarkGray
        Write-Host "    current: $(Current); sirve: $(Served)" -ForegroundColor DarkGray
        Check ($err -match "/health responde con release=$([regex]::Escape($r1)), pero se esperaba release=$([regex]::Escape($r2)): el código que responde no es el de releases/$([regex]::Escape($r2))") 'con health.releaseField: responde el otro release, y lo dice'
        Check ($err -match "Se volvió a $([regex]::Escape($r1)).*reiniciado y verificado") 'vuelve al release en que estaba, verificado'
        Check ((Current) -eq $r1) 'current quedó en r1'
        Check ((Get-LiveRelease) -eq $r1) 'el proceso vivo corre desde r1'
        Check ((Get-ServerHistory)[-1] -match "`trevert`t$([regex]::Escape($r2))`t$([regex]::Escape($r1))`t") 'el historial registra la vuelta como revert'
        # Sin health.releaseField, el sondeo de procesos lo encuentra por el script.
        Set-Identity $false
        $err = Invoke-Rollback $r2
        Set-Identity $true
        Write-Host "    $err" -ForegroundColor DarkGray
        Check ($err -match "$APP \(pid \d+\) corre desde releases/$([regex]::Escape($r2)), pero su script viene de releases/$([regex]::Escape($r1))") 'sin health.releaseField: nombra el proceso y el release del que viene su script'
        Check (((Current) -eq $r1) -and ((Get-LiveRelease) -eq $r1)) 'y también vuelve a r1'
        Invoke-InContainer -AsDeploy "cp /tmp/eco.bak $eco" | Out-Null

        # ── K. El destino pierde o cambia PORT después del plan ─────────────
        Write-Host "==> K. El destino pierde PORT entre el plan y el cambio" -ForegroundColor Cyan
        Reset-ToR1
        $envR2 = "$rel/$r2/.env"
        Invoke-InContainer -AsDeploy "cp $envR2 /tmp/env.bak" | Out-Null
        $before = (Get-ServerHistory).Count
        $err = Invoke-RollbackRacing $r2 { Invoke-InContainer -AsDeploy "sed -i '/^PORT=/d' $envR2" | Out-Null }
        Write-Host "    $err" -ForegroundColor DarkGray
        Check ($err -match "No se movió 'current'") 'sin PORT, el servidor no mueve current'
        Check ($err -match "'current' apunta a $([regex]::Escape($r1)), según el servidor") 'y dice a qué apunta current, según el servidor'
        Check ((Current) -eq $r1) 'current sigue en r1'
        Check ((Get-ServerHistory).Count -eq $before) 'nada quedó en el historial'
        Check ((Get-LiveRelease) -eq $r1) 'el proceso no se tocó'
        Invoke-InContainer -AsDeploy "cp /tmp/env.bak $envR2" | Out-Null
        $err = Invoke-RollbackRacing $r2 { Invoke-InContainer -AsDeploy "sed -i 's/^PORT=.*/PORT=3199/' $envR2" | Out-Null }
        Write-Host "    $err" -ForegroundColor DarkGray
        Check ($err -match "No se movió 'current'") 'un PORT distinto del que vio el plan tampoco mueve current'
        Check (((Current) -eq $r1) -and ((Get-ServerHistory).Count -eq $before)) 'current y el historial siguen igual'
        Invoke-InContainer -AsDeploy "cp /tmp/env.bak $envR2" | Out-Null

        # ── L. current cambia después del plan ──────────────────────────────
        Write-Host "==> L. 'current' cambia entre el plan y el cambio" -ForegroundColor Cyan
        Reset-ToR1
        $before = (Get-ServerHistory).Count
        $err = Invoke-RollbackRacing $r2 { Invoke-InContainer -AsDeploy "ln -sfn $rel/$r2 /opt/app/$APP/current" | Out-Null }
        Write-Host "    $err" -ForegroundColor DarkGray
        Check ($err -match 'cambió desde el plan') 'se niega: current cambió desde el plan'
        Check ($err -match "'current' apunta a $([regex]::Escape($r2))") 'dice a qué release apunta current ahora, según el servidor'
        Check ($err -notmatch "sigue siendo $([regex]::Escape($r1))") 'no dice que sigue el release que vio el plan'
        Check ((Get-ServerHistory).Count -eq $before) 'nada quedó en el historial'
        Invoke-InContainer -AsDeploy "ln -sfn $rel/$r1 /opt/app/$APP/current" | Out-Null

        # ── M. .env enlazado ────────────────────────────────────────────────
        Write-Host "==> M. Un .env enlazado: propio, compartido o de fuera" -ForegroundColor Cyan
        Reset-ToR1
        Invoke-InContainer -AsDeploy "for r in $r1 $r2; do mv $rel/`$r/.env $rel/`$r/settings.env && ln -s settings.env $rel/`$r/.env; done" | Out-Null
        $planOut = (Publish-NodeApi -RollbackTo $r2 -Plan 6>&1 | Out-String)
        Check ($planOut -match 'Config:.*vuelve el \.env del release destino') 'un enlace a un archivo del propio release es su .env'
        Check ($planOut -match 'Solo en destino:.*FEATURE_X') 'y se comparan sus claves'
        Check ($planOut -match 'Vuelve:.*su \.env') 'el .env vuelve con el release'
        Check ($planOut -notmatch 'sale de shared/\.env') 'no se confunde con shared/.env'

        Invoke-InContainer "install -d /etc/$APP && cp $rel/$r2/settings.env /etc/$APP/api.env && chmod 644 /etc/$APP/api.env" | Out-Null
        Invoke-InContainer -AsDeploy "ln -sfn /etc/$APP/api.env $envR2" | Out-Null
        $planOut = (Publish-NodeApi -RollbackTo $r2 -Plan 6>&1 | Out-String)
        Check ($planOut -match "Config:.*/etc/$APP/api\.env.*fuera del release y de shared/") 'un enlace a otro sitio se nombra con su ruta'
        Check ($planOut -match 'Para hacerlo:') 'es un aviso: no bloquea'

        # Los dos releases enlazan al mismo archivo de fuera: sigue siendo un aviso (ADR 0027 §3).
        Invoke-InContainer -AsDeploy "ln -sfn /etc/$APP/api.env $rel/$r1/.env" | Out-Null
        $planRecs = @(Publish-NodeApi -RollbackTo $r2 -Plan 6>&1)
        $configRow = $planRecs | Where-Object { "$($_.MessageData)" -match '^\s*Config:' } | Select-Object -First 1
        Write-Host "    $($configRow.MessageData)" -ForegroundColor DarkGray
        Check ("$($configRow.MessageData)" -match "los dos releases enlaza a /etc/$APP/api\.env.*no vuelve con el rollback") 'el mismo archivo de fuera en los dos releases se nombra con su ruta'
        Check ("$($configRow.MessageData.ForegroundColor)" -eq 'Yellow') 'y es un aviso, no una fila informativa'
        Check (($planRecs | Out-String) -match 'Claves:.*las mismas en los dos releases') 'y se comparan sus claves'
        Check (($planRecs | Out-String) -match 'Para hacerlo:') 'sin bloquear'

        Invoke-InContainer -AsDeploy "mkdir -p /opt/app/$APP/shared && cp $rel/$r1/settings.env /opt/app/$APP/shared/.env && for r in $r1 $r2; do ln -sfn /opt/app/$APP/shared/.env $rel/`$r/.env; done" | Out-Null
        $planOut = (Publish-NodeApi -RollbackTo $r2 -Plan 6>&1 | Out-String)
        Check ($planOut -match 'Config:.*sale de shared/\.env del servidor y no cambia') 'un enlace a shared/.env sigue siendo el compartido'

        # De vuelta: cada .env en su release (mv reemplaza el enlace), shared/ y /etc/<app> fuera.
        Invoke-InContainer -AsDeploy "for r in $r1 $r2; do mv -f $rel/`$r/settings.env $rel/`$r/.env; done && mv /opt/app/$APP/shared /tmp/shared.m" | Out-Null
        Invoke-InContainer "mv /etc/$APP /tmp/etc-app.m" | Out-Null
        Check (($null -eq (Invoke-Rollback $r2)) -and ((Get-LiveRelease) -eq $r2)) 'con los .env de vuelta, el rollback a r2 verifica'

        # ── O. Un arranque que corre otro código ────────────────────────────
        Write-Host "==> O. El ecosystem del destino arranca con --eval" -ForegroundColor Cyan
        # El directorio y el script del proceso son los del destino, y el healthcheck responde con
        # su release (el --eval carga el server.js del propio destino); pero con --eval el código
        # no sale de un archivo, y eso no se acepta.
        $patchEco = {
            param([hashtable]$Fields)
            $json = $Fields | ConvertTo-Json -Compress
            Invoke-InContainer -AsDeploy -Vars @{ ECO = $eco; PATCH = $json } @'
cp "$ECO" /tmp/eco.bak
node -e 'const fs = require("fs"), p = process.env.ECO; const e = JSON.parse(fs.readFileSync(p)); Object.assign(e.apps[0], JSON.parse(process.env.PATCH)); fs.writeFileSync(p, JSON.stringify(e));'
'@ | Out-Null
        }
        Reset-ToR1
        & $patchEco @{ interpreter_args = @('--eval', "require(`"$rel/$r2/server.js`")") }
        $err = Invoke-Rollback $r2
        Write-Host "    $err" -ForegroundColor DarkGray
        Check ($err -match "$APP \(pid \d+\) arranca con --eval: .*no se puede verificar") 'con --eval: nombra el proceso y la opción'
        Check ($err -notmatch 'se esperaba release=') 'aunque el healthcheck respondió el release destino'
        Check ($err -match "Se volvió a $([regex]::Escape($r1)).*reiniciado y verificado") 'y vuelve al release en que estaba, verificado'
        Check (((Current) -eq $r1) -and ((Get-LiveRelease) -eq $r1)) 'current y el proceso vivo quedaron en r1'
        Check ((Served) -match [regex]::Escape("`"release`":`"$r1`"")) 'y responde r1'
        Invoke-InContainer -AsDeploy "cp /tmp/eco.bak $eco" | Out-Null

        # ── T. Arranques que cargan el código de otro release ───────────────
        Write-Host "==> T. Arranques que cargan el código de r1 en el proceso de r2 (antes, falsos verdes)" -ForegroundColor Cyan
        # inject.js de r1 deja una marca, carga el server.js de r1 (que responde su release) y anula
        # el listen del server.js de r2. El directorio, el script y el healthcheck del proceso están
        # bien; solo health.releaseField dice que responde r1. La marca prueba, aparte del cmdlet,
        # que el código de r1 corrió.
        $mark = '/dev/shm/redesign-inject'
        Invoke-InContainer -AsDeploy -Vars @{ R1DIR = "$rel/$r1"; R2DIR = "$rel/$r2"; MARK = $mark } @'
cat > "$R1DIR/inject.js" <<EOF
require("fs").writeFileSync("$MARK", String(process.pid));
require(__dirname + "/server.js");
require("http").Server.prototype.listen = function () { return this; };
EOF
echo "NODE_OPTIONS=--require $R1DIR/inject.js" > "$R2DIR/node.env"
printf '#!/bin/bash\necho $$ > %s\nexec node %s/server.js\n' "$MARK" "$R1DIR" > "$R2DIR/start.sh"
'@ | Out-Null
        $r1Url = "file:///opt/app/$APP/releases/$($r1.Replace('+', '%2B'))/inject.js"
        $falseGreens = [ordered]@{
            'ruta léxica current/..'      = @{ node_args = @('-r', "/opt/app/$APP/current/../releases/$r1/inject.js") }
            'URL file: con %2B'           = @{ node_args = @('--import', $r1Url) }
            '--env-file con NODE_OPTIONS' = @{ node_args = @('--env-file=./node.env') }
            'NODE_OPTIONS en env'         = @{ env = @{ NODE_ENV = 'production'; NODE_OPTIONS = "--require $rel/$r1/inject.js" } }
            'intérprete bash'             = @{ script = 'start.sh'; interpreter = 'bash' }
        }
        foreach ($case in $falseGreens.GetEnumerator()) {
            Reset-ToR1
            Invoke-InContainer -AsDeploy "rm -f $mark" | Out-Null
            & $patchEco $case.Value
            $err = Invoke-Rollback $r2
            Write-Host "    $err" -ForegroundColor DarkGray
            Check ($err -match "responde con release=$([regex]::Escape($r1)), pero se esperaba release=$([regex]::Escape($r2))") "[$($case.Key)] responde r1: fallo con el esperado y el recibido"
            Check ($err -match "Se volvió a $([regex]::Escape($r1)).*reiniciado y verificado") "[$($case.Key)] y vuelve a r1, verificado"
            Check ((Invoke-InContainer -AsDeploy "test -s $mark && echo si") -eq 'si') "[$($case.Key)] el código de r1 corrió en el proceso de r2 (marca)"
            Check ((Current) -eq $r1) "[$($case.Key)] current quedó en r1"
            Invoke-InContainer -AsDeploy "cp /tmp/eco.bak $eco" | Out-Null
        }
        Invoke-InContainer -AsDeploy "rm -f $mark $rel/$r1/inject.js $rel/$r2/node.env $rel/$r2/start.sh" | Out-Null

        # ── U. Un proceso por un alias fuera de la app (H5) ─────────────────
        Write-Host "==> U. Un proceso que corre por un alias de releases/<r1> fuera de la app" -ForegroundColor Cyan
        # /tmp/demo-alias -> releases/<r1>: sus rutas no empiezan por la carpeta de la app, pero
        # resueltas sí. El healthcheck lo atiende el destino; el proceso del alias sigue en r1.
        foreach ($identity in $true, $false) {
            Reset-ToR1
            Set-Identity $identity
            Invoke-InContainer -AsDeploy "ln -sfn $rel/$r1 /tmp/demo-alias && cd /tmp/demo-alias && PORT=3199 pm2 start /tmp/demo-alias/server.js --name $APP-legacy --cwd /tmp/demo-alias >/dev/null" | Out-Null
            $err = Invoke-Rollback $r2
            Set-Identity $true
            Write-Host "    $err" -ForegroundColor DarkGray
            Check ($err -match "$APP-legacy \(pid \d+\) corre desde releases/$([regex]::Escape($r1))") "[releaseField: $identity] nombra el proceso del alias y su release"
            Check ($err -match "Se volvió a $([regex]::Escape($r1)).*reiniciado y verificado") "[releaseField: $identity] y vuelve a r1, verificado"
            Invoke-InContainer -AsDeploy "pm2 delete $APP-legacy >/dev/null; rm -f /tmp/demo-alias" | Out-Null
        }

        # ── V. Otro proceso atiende el puerto (H6) ──────────────────────────
        Write-Host "==> V. Otro proceso atiende el puerto del healthcheck" -ForegroundColor Cyan
        # El destino escucha en otro puerto (env.PORT del ecosystem) y, justo antes del
        # healthcheck, un proceso suelto de r1 toma el del healthcheck; se va justo antes de la
        # vuelta, que así puede arrancar r1 en su puerto.
        Invoke-InContainer -AsDeploy "cp $rel/$r1/server.js $rel/$r1/stray.js" | Out-Null
        $stopStray = { Invoke-InContainer 'pkill -f "stray\.js$" || true' | Out-Null }
        $startStray = {
            docker exec -d -u deploy -w "$rel/$r1" -e PORT=$PORT $CONTAINER node "$rel/$r1/stray.js" | Out-Null
            Invoke-InContainer "for i in `$(seq 1 50); do curl -fs http://127.0.0.1:$PORT/health >/dev/null && break; sleep 0.1; done" | Out-Null
            $global:MacssBeforeSwitch = $stopStray
        }
        foreach ($identity in $true, $false) {
            Reset-ToR1
            Set-Identity $identity
            & $patchEco @{ env = @{ NODE_ENV = 'production'; PORT = '3199' } }
            $global:MacssBeforeHealth = $startStray
            try { $err = Invoke-Rollback $r2 }
            finally { $global:MacssBeforeHealth = $null; $global:MacssBeforeSwitch = $null; & $stopStray; Set-Identity $true }
            Write-Host "    $err" -ForegroundColor DarkGray
            $want = if ($identity) { "responde con release=$([regex]::Escape($r1)), pero se esperaba release=$([regex]::Escape($r2))" }
                    else { "el puerto $PORT lo atiende el pid \d+ \(node\), que no es de la app" }
            Check ($err -match $want) "[releaseField: $identity] el puerto lo atiende otro proceso: fallo que lo dice"
            Check ($err -match "Se volvió a $([regex]::Escape($r1)).*reiniciado y verificado") "[releaseField: $identity] y vuelve a r1, verificado"
            Invoke-InContainer -AsDeploy "cp /tmp/eco.bak $eco" | Out-Null
        }
        Invoke-InContainer -AsDeploy "rm -f $rel/$r1/stray.js" | Out-Null

        # ── W. Arranques legítimos ──────────────────────────────────────────
        Write-Host "==> W. Arranques legítimos: el rollback verifica" -ForegroundColor Cyan
        Invoke-InContainer -AsDeploy "echo '// precarga propia' > $rel/$r2/hook.js" | Out-Null
        $legit = [ordered]@{
            'opciones de node y -r propio' = @{ node_args = @('--max-old-space-size=128', '--enable-source-maps', '--inspect=127.0.0.1:0', '-r', './hook.js') }
            'cluster con node_args'        = @{ exec_mode = 'cluster'; instances = 2; node_args = '--max-old-space-size=128' }
        }
        foreach ($case in $legit.GetEnumerator()) {
            Reset-ToR1
            & $patchEco $case.Value
            $err = Invoke-Rollback $r2
            if ($err) { Write-Host "    $err" -ForegroundColor DarkGray }
            Check (($null -eq $err) -and ((Current) -eq $r2)) "[$($case.Key)] el rollback a r2 verifica"
            Check ((Served) -match [regex]::Escape("`"release`":`"$r2`"")) "[$($case.Key)] y responde r2"
            Invoke-InContainer -AsDeploy "cp /tmp/eco.bak $eco" | Out-Null
        }
        Reset-ToR1
        Check (($null -eq (Invoke-Rollback $r2)) -and ((Get-LiveRelease) -eq $r2)) 'con el ecosystem de vuelta, el rollback a r2 verifica'

        # ── P. Un espacio o una comilla en el nombre del release ────────────
        Write-Host "==> P. Los comandos manuales se pegan tal cual con un espacio o una comilla en el release" -ForegroundColor Cyan
        # Desde un release así, con el destino y la vuelta sin arrancar, el error da los comandos
        # del symlink y del reinicio. Se pegan como los copiaría quien opera; ssh lee el alias de
        # un config propio, porque el de la prueba está en el USERPROFILE falso.
        $pasteCfg = Join-Path $workDir 'ssh_config_pegar'
        Set-Content -LiteralPath $pasteCfg -Value @(
            'Host contenedor'
            '    HostName 127.0.0.1'
            '    User deploy'
            "    Port $SshHostPort"
            "    IdentityFile $($keyPath.Replace('\', '/'))"
            "    UserKnownHostsFile $($knownHosts.Replace('\', '/'))"
            '    BatchMode yes'
        )
        $sshExe = (Get-Command ssh -CommandType Application | Select-Object -First 1).Source
        function Invoke-Pasted([string]$Command) {
            try {
                $out = & { function ssh { & $sshExe -F $pasteCfg @args }; Invoke-Expression $Command } 2>&1
                [pscustomobject]@{ Code = $LASTEXITCODE; Out = ($out | Out-String) }
            } catch {
                [pscustomobject]@{ Code = -1; Out = "PowerShell no lo pudo leer: $($_.Exception.Message)" }
            }
        }
        foreach ($odd in "$r2 blue", "$r2 blue's") {
            Reset-ToR1
            $names = @{ APPDIR = "/opt/app/$APP"; ODD = $odd; R1 = $r1; R2 = $r2 }
            Invoke-InContainer -AsDeploy -Vars $names @'
set -e
cp -a "$APPDIR/releases/$R2" "$APPDIR/releases/$ODD"
sed -i "s|^release=.*|release=$ODD|" "$APPDIR/releases/$ODD/RELEASE"
ln -sfn "$APPDIR/releases/$ODD" "$APPDIR/current"
echo 'process.exit(1);' > "$APPDIR/releases/$ODD/server.js"
cp "$APPDIR/releases/$R1/server.js" /tmp/server.r1 && echo 'process.exit(1);' > "$APPDIR/releases/$R1/server.js"
'@ | Out-Null
            $err = Invoke-Rollback $r1
            Write-Host "    $err" -ForegroundColor DarkGray
            $m = [regex]::Match("$err", 'a mano: (ssh .*?) y para levantarla: (ssh .*)$')
            Check $m.Success "[$odd] el error da el comando del symlink y el del reinicio"
            # Quien opera arregla el release y pega; antes, current queda en otro sitio, para que
            # el comando del symlink tenga algo que hacer.
            Invoke-InContainer -AsDeploy -Vars $names @'
cp "$APPDIR/releases/$R2/server.js" "$APPDIR/releases/$ODD/server.js"
cp /tmp/server.r1 "$APPDIR/releases/$R1/server.js"
ln -sfn "$APPDIR/releases/$R1" "$APPDIR/current"
'@ | Out-Null
            if ($m.Success) {
                Write-Host "    pega: $($m.Groups[1].Value)" -ForegroundColor DarkGray
                $link = Invoke-Pasted $m.Groups[1].Value
                Check (($link.Code -eq 0) -and ((Current) -eq $odd)) "[$odd] el comando del symlink, pegado, deja current en ese release $($link.Out)"
                Write-Host "    pega: $($m.Groups[2].Value)" -ForegroundColor DarkGray
                $restart = Invoke-Pasted $m.Groups[2].Value
                Start-Sleep -Seconds 2
                Check (($restart.Code -eq 0) -and ((Served) -match [regex]::Escape("`"release`":`"$odd`""))) "[$odd] el del reinicio, pegado, lo deja sirviendo"
            }
            Reset-ToR1
            Invoke-InContainer -AsDeploy -Vars $names 'rm -rf -- "${APPDIR:?}/releases/${ODD:?}"' | Out-Null
        }

        # ── Q. Otra operación mueve current antes de la vuelta ──────────────
        Write-Host "==> Q. Otra operación mueve 'current' antes de la vuelta automática" -ForegroundColor Cyan
        Reset-ToR1
        $other = "$r1-otro"
        $names = @{ APPDIR = "/opt/app/$APP"; OTHER = $other; R1 = $r1; R2 = $r2 }
        Invoke-InContainer -AsDeploy -Vars $names @'
set -e
cp -a "$APPDIR/releases/$R1" "$APPDIR/releases/$OTHER"
sed -i "s|^release=.*|release=$OTHER|" "$APPDIR/releases/$OTHER/RELEASE"
cp "$APPDIR/releases/$R2/server.js" /tmp/server.r2 && echo 'process.exit(1);' > "$APPDIR/releases/$R2/server.js"
'@ | Out-Null
        # El paso corre antes del primer cambio y deja otro para antes del segundo: la vuelta.
        $err = Invoke-RollbackRacing $r2 { $global:MacssBeforeSwitch = { Invoke-InContainer -AsDeploy "ln -sfn $rel/$other /opt/app/$APP/current" | Out-Null } }
        Write-Host "    $err" -ForegroundColor DarkGray
        Check ($err -match "la vuelta a $([regex]::Escape($r1)) también falló \(código 3: otra operación") 'la vuelta se niega: otra operación movió current'
        Check ($err -match "'current' apunta a $([regex]::Escape($other)), según el servidor") 'el error dice a qué apunta current, según el servidor'
        Check ($err -notmatch 'puede estar en') 'no supone dónde quedó'
        Check ((Current) -eq $other) 'y es a donde apunta'
        Check ($err -match ([regex]::Escape("ln -sfn $rel/$r1 /opt/app/$APP/current.tmp"))) 'y da el comando para dejarlo en el release de origen'
        Invoke-InContainer -AsDeploy -Vars $names @'
cp /tmp/server.r2 "$APPDIR/releases/$R2/server.js"
ln -sfn "$APPDIR/releases/$R1" "$APPDIR/current"
rm -rf -- "${APPDIR:?}/releases/${OTHER:?}"
'@ | Out-Null
        Check ($null -eq (Invoke-Rollback $r2)) 'arreglado, el rollback a r2 verifica'

        # ── R. La vuelta automática no puede mover current (4 y 75) ─────────
        Write-Host "==> R. La vuelta automática falla con 4 o 75: el error dice en qué quedó current" -ForegroundColor Cyan
        # El destino no arranca y, justo antes de la vuelta, el release de origen pierde su RELEASE
        # (código 4) u otra operación toma el bloqueo (código 75): 'current' queda en el destino.
        $names = @{ APPDIR = "/opt/app/$APP"; R1 = $r1; R2 = $r2 }
        $cases = @(
            @{
                Code = 4; Why = 'ya no existe o está incompleto'
                Before = { Invoke-InContainer -AsDeploy "mv $rel/$r1/RELEASE /tmp/RELEASE.r1" | Out-Null }
                After = { Invoke-InContainer -AsDeploy "mv /tmp/RELEASE.r1 $rel/$r1/RELEASE" | Out-Null }
            }
            @{
                Code = 75; Why = 'otra operación \(despliegue o rollback\) está en curso'
                Before = { docker exec -d -u deploy $CONTAINER flock /opt/app/$APP/.macss/lock sleep 30 | Out-Null; Start-Sleep -Seconds 1 }
                After = { Invoke-InContainer 'pkill -f "^sleep 30$" || true' | Out-Null; Start-Sleep -Seconds 1 }
            }
        )
        foreach ($c in $cases) {
            Reset-ToR1
            Invoke-InContainer -AsDeploy -Vars $names 'cp "$APPDIR/releases/$R2/server.js" /tmp/server.r2 && echo "process.exit(1);" > "$APPDIR/releases/$R2/server.js"' | Out-Null
            # El paso corre antes del primer cambio y deja el del caso para antes de la vuelta.
            $err = Invoke-RollbackRacing $r2 { $global:MacssBeforeSwitch = $c.Before }
            Write-Host "    $err" -ForegroundColor DarkGray
            Check ($err -match "la vuelta a $([regex]::Escape($r1)) también falló \(código $($c.Code): [^)]*$($c.Why)") "[$($c.Code)] la vuelta se niega y dice por qué"
            Check ($err -match "'current' apunta a $([regex]::Escape($r2)), según el servidor") "[$($c.Code)] el error dice a qué apunta current, según el servidor"
            Check ($err -notmatch 'puede estar en') "[$($c.Code)] no supone dónde quedó"
            Check ((Current) -eq $r2) "[$($c.Code)] y es a donde apunta"
            & $c.After
            Invoke-InContainer -AsDeploy -Vars $names 'cp /tmp/server.r2 "$APPDIR/releases/$R2/server.js"' | Out-Null
        }
        Reset-ToR1
        Check (((Current) -eq $r1) -and ((Get-LiveRelease) -eq $r1)) 'arreglado, vuelve a r1 y verifica'

        # ── S. Un sondeo de procesos que no terminó bien ────────────────────
        Write-Host "==> S. El sondeo de procesos falla o llega incompleto: vuelta automática" -ForegroundColor Cyan
        # El destino arranca y sus procesos corren desde él: lo único que falla es el sondeo. Con
        # 'exit 3' al final ya imprimió todo lo que tenía; con 'trap - EXIT' termina con 0 sin su
        # marca de fin. Ninguno de los dos es un verde.
        foreach ($c in @(@{ Tail = 'exit 3'; Want = 'el sondeo de procesos terminó con código 3' },
                         @{ Tail = 'trap - EXIT'; Want = 'incompleta' })) {
            Reset-ToR1
            $global:MacssProbeTail = $c.Tail
            try { $err = Invoke-Rollback $r2 } finally { $global:MacssProbeTail = $null }
            Write-Host "    $err" -ForegroundColor DarkGray
            Check ($err -match [regex]::Escape($c.Want)) "[$($c.Tail)] el error dice que el sondeo no terminó bien"
            Check ($err -match "Se volvió a $([regex]::Escape($r1)).*reiniciado y verificado") "[$($c.Tail)] vuelve al release en que estaba, verificado"
            Check ((Current) -eq $r1) "[$($c.Tail)] current quedó en r1"
        }

        # ── N. systemd: el MainPID ──────────────────────────────────────────
        Write-Host "==> N. El sondeo de procesos con systemd" -ForegroundColor Cyan
        # Sin systemd en el contenedor: un systemctl que solo responde el MainPID, de un node que
        # arrancó con su directorio en r1 y el script de r2, como lo dejaría una unidad editada.
        Invoke-InContainer @"
cat > /usr/local/bin/systemctl <<'SH'
#!/bin/bash
[ "`$*" = "show -p MainPID --value $APP" ] && cat /tmp/main.pid
SH
chmod +x /usr/local/bin/systemctl
"@ | Out-Null
        Invoke-InContainer -AsDeploy "cd $rel/$r1 && { PORT=3198 nohup node $rel/$r2/server.js >/dev/null 2>&1 & echo `$! > /tmp/main.pid; }" | Out-Null
        $probe = & (Get-Module macss-devops) {
            param($AppDir, $Name)
            Get-BashScript -ScriptName 'Test-NodeProcessRelease.sh' -Placeholders @{ '__APP_DIR__' = $AppDir; '__NAME__' = $Name; '__PROCESS_MANAGER__' = 'systemd'; '__PORT__' = '3198' }
        } "/opt/app/$APP" $APP
        $lines = @(Invoke-InContainer -AsDeploy $probe) -join "`n"
        Write-Host "    $lines" -ForegroundColor DarkGray
        Check ($lines -match "PROC:$APP`t\d+`t$([regex]::Escape($r1))`t$([regex]::Escape($r2))`t-`t-") 'informa el release de su directorio y el de su script por separado'
        $mainPid = "$(Invoke-InContainer 'cat /tmp/main.pid')".Trim()
        Check ($lines -match "LISTEN:$mainPid`tapp`tnode") 'y que el puerto lo atiende el MainPID'
        Invoke-InContainer 'kill "$(cat /tmp/main.pid)"; rm -f /usr/local/bin/systemctl /tmp/main.pid' | Out-Null

        # ── X. Un despliegue cuyo código responde otro release ──────────────
        Write-Host "==> X. Un despliegue cuyo healthcheck responde otro release" -ForegroundColor Cyan
        # El server.js del commit nuevo no lee su RELEASE: responde un id fijo, como un build que
        # quedó con el de antes.
        $src = @(Get-Content (Join-Path $project 'server.js'))
        Set-Content (Join-Path $project 'server.js') ($src -replace '^const release = .*$', "const release = `"$r1`";")
        $r3 = Commit 'tercero'
        $err = $null
        try { Publish-NodeApi -Apply -AutoApprove 6>$null | Out-Null } catch { $err = $_.Exception.Message }
        Write-Host "    $err" -ForegroundColor DarkGray
        Check ($err -match "/health responde con release=$([regex]::Escape($r1)), pero se esperaba release=$([regex]::Escape($r3)): el código que responde no es el de releases/$([regex]::Escape($r3))") 'el despliegue falla con el release esperado y el recibido'
        Check ($err -match 'Revise logs con: ssh ') 'y dice cómo ver los logs'
    }
    finally { Pop-Location }
}
catch {
    Fail "excepción: $($_.Exception.Message)"
}
finally {
    Write-Host "==> Limpieza..." -ForegroundColor DarkGray
    if ($userProfilePrevio) { $env:USERPROFILE = $userProfilePrevio }
    Remove-Variable -Name MacssBeforeSwitch, MacssProbeTail, MacssBeforeHealth -Scope Global -ErrorAction SilentlyContinue
    docker rm -f $CONTAINER 2>$null | Out-Null
    & ssh-keygen -R $HOSTKEY 2>$null | Out-Null
    Remove-Module macss-devops -ErrorAction SilentlyContinue
    if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue }
}

if ($script:failures -gt 0) {
    Write-Host "FALLARON $script:failures ASERCIONES" -ForegroundColor Red
    exit 1
}
Write-Host 'ALL NODEAPI ROLLBACK CONTAINER TESTS PASSED' -ForegroundColor Green
