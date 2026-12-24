<#
.SYNOPSIS
Publish-NodeApi -ShowReleases y -RollbackTo de punta a punta (ADR 0026, ADR 0027): el cmdlet real
contra un contenedor con sshd, node y pm2, desplegando como un usuario sin sudo.

.DESCRIPTION
  A. Dos despliegues dejan el historial y -ShowReleases marca current y previous, con la ayuda.
  B. -RollbackTo sin -Plan ni -Apply solo muestra el plan: claves del .env por nombre (nunca
     valores), puerto y lo que no vuelve.
  C. -RollbackTo previous -Apply: healthcheck en verde, el proceso vivo corre desde el release
     destino y el historial lo registra.
  D. Repetir -RollbackTo previous deshace el rollback.
  E. El release activo como destino no hace nada.
  F. Un destino inexistente o incompleto falla sin mover current.
  G. Con otra operación en curso (bloqueo) falla sin mover current.
  H. Un destino que no arranca: vuelta automática al release en que estaba, reiniciado y verificado.
  I. Un proceso que sigue corriendo desde otro release es un fallo aunque el healthcheck esté en
     verde: vuelta automática.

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

function Invoke-InContainer([string]$Script, [switch]$AsDeploy) {
    $lf = ($Script -replace "`r`n", "`n") -replace "`r", "`n"
    $out = if ($AsDeploy) { docker exec -u deploy -e HOME=/home/deploy $CONTAINER bash -c $lf } else { docker exec $CONTAINER bash -c $lf }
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
    Set-Content (Join-Path $project 'publish.yaml') @(
        'runtime:'
        '  processManager: pm2'
        '  build: false'
        '  entrypoint: server.js'
        '  env:'
        '    NODE_ENV: production'
        'health:'
        '  retries: 4'
        '  interval: 1'
    )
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
        Publish-NodeApi -Apply -AutoApprove 6>$null | Out-Null
        Check ((Current) -eq $r1) "primer despliegue: current -> $r1"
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
        Check ((Current) -eq $r2) 'el plan no movió current'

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
        Check ((Invoke-Rollback $r1) -match 'otra operación') 'falla con el bloqueo tomado'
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
    }
    finally { Pop-Location }
}
catch {
    Fail "excepción: $($_.Exception.Message)"
}
finally {
    Write-Host "==> Limpieza..." -ForegroundColor DarkGray
    if ($userProfilePrevio) { $env:USERPROFILE = $userProfilePrevio }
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
