<#
.SYNOPSIS
Publish-StaticWeb -ShowReleases y -RollbackTo de punta a punta (ADR 0026): el cmdlet real contra
un contenedor con sshd y nginx, desplegando como un usuario sin sudo.

.DESCRIPTION
  A. Dos despliegues dejan el historial y -ShowReleases marca current y previous, con la ayuda.
  B. -RollbackTo sin -Plan ni -Apply solo muestra el plan.
  C. -RollbackTo previous -Apply vuelve al release anterior y nginx lo sirve.
  D. Repetir -RollbackTo previous deshace el rollback.
  E. El release activo como destino no hace nada.
  F. Un destino inexistente o incompleto falla sin mover current.
  G. Con otra operación en curso (bloqueo) falla sin mover current.
  H. Si lo servido no verifica, vuelve solo al release en que estaba y lo registra como revert.

Opt-in: no lo recoge la corrida Pester de CI (igual que los *.container.test.*).

.NOTES
Requiere: docker, ssh, scp, ssh-keygen, git. Usa el puerto host 22025.
#>
[CmdletBinding()]
param([int]$SshHostPort = 22025)

$ErrorActionPreference = 'Stop'
$CONTAINER = 'macss-staticweb-rollback-test'
$IMG = 'debian:bookworm-slim'
$HOSTKEY = "[127.0.0.1]:$SshHostPort"
$workDir = Join-Path ([IO.Path]::GetTempPath()) "staticweb-rb-$([guid]::NewGuid().ToString('N').Substring(0,8))"
$keyPath = Join-Path $workDir 'id_ed25519'
$project = Join-Path $workDir 'web'
$script:failures = 0

function Fail($msg) { Write-Host "  FAIL: $msg" -ForegroundColor Red; $script:failures++ }
function Pass($msg) { Write-Host "  ok: $msg" -ForegroundColor Green }
function Check([bool]$cond, [string]$what) { if ($cond) { Pass $what } else { Fail $what } }

function Invoke-InContainer([string]$Script) {
    $lf = ($Script -replace "`r`n", "`n") -replace "`r", "`n"
    $out = docker exec $CONTAINER bash -c $lf
    if ($LASTEXITCODE -ne 0) { throw "docker exec falló (exit $LASTEXITCODE): $lf" }
    return $out
}

foreach ($tool in 'docker', 'ssh', 'scp', 'ssh-keygen', 'git') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Falta '$tool' en el PATH." }
}

try {
    New-Item -ItemType Directory -Path $workDir -Force | Out-Null

    # ── Servidor: sshd + nginx + sudo ───────────────────────────────────────
    docker rm -f $CONTAINER 2>$null | Out-Null
    Write-Host "==> Arrancando servidor ($IMG) en 127.0.0.1:$SshHostPort..." -ForegroundColor Cyan
    docker run -d --name $CONTAINER -p "${SshHostPort}:22" $IMG sleep infinity | Out-Null
    Invoke-InContainer 'apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server nginx-light iproute2 curl sudo procps >/dev/null && rm -f /etc/nginx/sites-enabled/default && nginx' | Out-Null
    Invoke-InContainer @'
cat > /usr/local/bin/systemctl <<"SH"
#!/bin/bash
case "$1" in reload) nginx -t && { nginx -s reload 2>/dev/null || nginx; } ;; *) : ;; esac
SH
chmod +x /usr/local/bin/systemctl
mkdir -p /run/sshd
useradd -m -s /bin/bash deploy
mkdir -p /home/deploy/.ssh && chmod 700 /home/deploy/.ssh
'@ | Out-Null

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

    # ── Módulo, con el destino apuntando al contenedor ──────────────────────
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    # Los valores se fijan en el cuerpo: una función no captura las variables de quien la define.
    $fake = "param(`$HostAlias, `$ConfigPath) @{ HostName = '127.0.0.1'; User = 'deploy'; Port = $SshHostPort; IdentityFile = '$keyPath' }"
    & (Get-Module macss-devops) { param($body) Set-Item -Path function:script:Read-SSHConfig -Value ([scriptblock]::Create($body)) } $fake

    # ── Proyecto: un sitio cuyo "build" escribe la variable del env file ────
    New-Item -ItemType Directory -Path $project | Out-Null
    Set-Content (Join-Path $project 'package.json') '{"name":"@demo/web","version":"1.0.0"}'
    Set-Content (Join-Path $project '.gitignore') @('.env', '.env.*', 'out/', '.macss/')
    Set-Content (Join-Path $project 'build.ps1') @(
        'New-Item -ItemType Directory -Force out | Out-Null'
        'Set-Content out/index.html "<html>api=$env:DEMO_API_URL alias=$env:MACSS_DEPLOY_SSH_ALIAS</html>"'
        'Set-Content out/casos.html "<html>casos $(git rev-parse --short HEAD)</html>"'
        'Set-Content out/404.html "<html>no existe</html>"'
    )
    Set-Content (Join-Path $project 'publish.yaml') @(
        'port: 8090'
        'build:'
        '  command: ./build.ps1'
        '  output: out'
        'routing: files'
    )
    Set-Content (Join-Path $project '.env') @('MACSS_DEPLOY_SSH_ALIAS=contenedor', 'DEMO_API_URL=https://api.example.test')
    git -C $project init -q
    git -C $project add -A
    git -C $project -c user.email=t@example.test -c user.name=t commit -q -m init
    $sha = (git -C $project rev-parse --short HEAD).Trim()
    $release = "v1.0.0+$sha"

    Invoke-InContainer @'
install -d -o deploy -g deploy -m 755 /var/www/web
cat > /etc/nginx/sites-available/web <<"NGX"
server {
    listen 127.0.0.1:8090;
    root /var/www/web/current;
    error_page 404 /404.html;
    location / { try_files $uri $uri.html $uri/ =404; }
}
NGX
ln -s /etc/nginx/sites-available/web /etc/nginx/sites-enabled/web && nginx -t && nginx -s reload
'@ | Out-Null

    function Commit([string]$msg) {
        Add-Content (Join-Path $project 'build.ps1') "# $msg"
        git -C $project -c user.email=t@example.test -c user.name=t commit -q -am $msg
        return "v1.0.0+$((git -C $project rev-parse --short HEAD).Trim())"
    }
    function Current { (Invoke-InContainer 'basename "$(readlink /var/www/web/current)"') }
    function Served { (Invoke-InContainer 'curl -s http://127.0.0.1:8090/macss-release.json') }
    # No "History": es un alias de Get-History y le gana a la función.
    function Get-ServerHistory { @(Invoke-InContainer 'cat /var/www/web/.macss/history') }

    Push-Location $project
    try {
        # ── A. Dos despliegues, historial y listado ─────────────────────────
        Write-Host "==> A. Dos despliegues y -ShowReleases" -ForegroundColor Cyan
        $r1 = $release
        Publish-StaticWeb -Apply -AutoApprove 6>$null | Out-Null
        $r2 = Commit 'segundo'
        Publish-StaticWeb -Apply -AutoApprove 6>$null | Out-Null
        Check ((Current) -eq $r2) "current -> $r2"
        $h = Get-ServerHistory
        Check ($h.Count -eq 2) 'el historial tiene una línea por despliegue'
        Check ($h[0] -match "`tdeploy`t-`t$([regex]::Escape($r1))`t") 'primer despliegue: desde - hacia r1'
        Check ($h[1] -match "`tdeploy`t$([regex]::Escape($r1))`t$([regex]::Escape($r2))`t[^`t]+@") 'segundo: desde r1 hacia r2, con quién'

        $show = (Publish-StaticWeb -ShowReleases 6>&1 | Out-String)
        Check ($show -match "$([regex]::Escape($r2)).*← current") '-ShowReleases marca current'
        Check ($show -match "$([regex]::Escape($r1)).*← previous") '-ShowReleases marca previous en la tabla'
        Check ($show -match "previous: $([regex]::Escape($r1))") '-ShowReleases dice cuál es previous'
        Check ($show -match [regex]::Escape('Publish-StaticWeb -EnvFile .env -RollbackTo previous -Plan')) '-ShowReleases da el comando de rollback'
        Check ((Current) -eq $r2) '-ShowReleases no cambió nada'

        # Volver a publicar el mismo commit (r2 -> r2) no cambia qué es previous.
        Publish-StaticWeb -Apply -AutoApprove 6>$null | Out-Null
        Check ((Get-ServerHistory)[-1] -match "`tdeploy`t$([regex]::Escape($r2))`t$([regex]::Escape($r2))`t") 'el redespliegue queda en el historial como r2 -> r2'
        $show = (Publish-StaticWeb -ShowReleases 6>&1 | Out-String)
        Check ($show -match "previous: $([regex]::Escape($r1))") 'después de un redespliegue del mismo release, previous sigue siendo r1'

        # ── B. -RollbackTo sin modo: solo el plan ───────────────────────────
        Write-Host "==> B. -RollbackTo sin -Plan ni -Apply" -ForegroundColor Cyan
        $planOut = (Publish-StaticWeb -RollbackTo previous 6>&1 | Out-String)
        Check ($planOut -match 'SOLO REPORTE') 'muestra el plan'
        Check ($planOut -match "Destino:.*$([regex]::Escape($r1)) \(previous\)") 'el plan resuelve previous'
        Check ((Current) -eq $r2) 'el plan no movió current'

        # ── C. Rollback a previous ──────────────────────────────────────────
        Write-Host "==> C. -RollbackTo previous -Apply" -ForegroundColor Cyan
        $res = Publish-StaticWeb -RollbackTo previous -Apply -AutoApprove 6>$null
        Check ((Current) -eq $r1) "current -> $r1"
        Check ((Served) -match [regex]::Escape("`"release`":`"$r1`"")) 'nginx sirve r1'
        Check ($res.Changed -and $res.Verified -and $res.From -eq $r2 -and $res.To -eq $r1) 'devuelve From/To/Changed/Verified'
        Check ((Get-ServerHistory)[-1] -match "`trollback`t$([regex]::Escape($r2))`t$([regex]::Escape($r1))`t") 'el historial registra el rollback'
        $show = (Publish-StaticWeb -ShowReleases 6>&1 | Out-String)
        Check ($show -match "previous: $([regex]::Escape($r2))") 'después del rollback, previous es el release del que se salió'

        # ── D. Deshacer el rollback ─────────────────────────────────────────
        Write-Host "==> D. -RollbackTo previous otra vez" -ForegroundColor Cyan
        Publish-StaticWeb -RollbackTo previous -Apply -AutoApprove 6>$null | Out-Null
        Check ((Current) -eq $r2) "current vuelve a $r2"

        # ── E. El activo como destino ───────────────────────────────────────
        Write-Host "==> E. Destino = release activo" -ForegroundColor Cyan
        $res = Publish-StaticWeb -RollbackTo $r2 -Apply -AutoApprove 6>$null
        Check (-not $res.Changed) 'no hace nada'
        Check ((Get-ServerHistory).Count -eq 5) 'no agrega línea al historial'

        # ── F. Destino inexistente o incompleto ─────────────────────────────
        Write-Host "==> F. Destino inexistente o incompleto" -ForegroundColor Cyan
        $err = $null
        try { Publish-StaticWeb -RollbackTo 'v9.9.9+fff0000' -Apply -AutoApprove 6>$null } catch { $err = $_.Exception.Message }
        Check ($err -match 'no existe') 'un release inexistente falla'
        Invoke-InContainer "mv /var/www/web/releases/$r1/index.html /tmp/index.bak" | Out-Null
        $err = $null
        try { Publish-StaticWeb -RollbackTo $r1 -Apply -AutoApprove 6>$null } catch { $err = $_.Exception.Message }
        Check ($err -match 'incompleto|falta index') 'un release incompleto falla'
        Check ((Current) -eq $r2) 'current no se movió'
        Invoke-InContainer "mv /tmp/index.bak /var/www/web/releases/$r1/index.html" | Out-Null

        # ── G. Bloqueo ──────────────────────────────────────────────────────
        Write-Host "==> G. Otra operación en curso" -ForegroundColor Cyan
        docker exec -d -u deploy $CONTAINER flock /var/www/web/.macss/lock sleep 30
        Start-Sleep -Seconds 1
        $err = $null
        try { Publish-StaticWeb -RollbackTo $r1 -Apply -AutoApprove 6>$null } catch { $err = $_.Exception.Message }
        Check ($err -match 'otra operación') 'falla con el bloqueo tomado'
        Check ((Current) -eq $r2) 'current no se movió'
        # Patrón anclado: ni el bash de este exec ni el 'sleep infinity' del contenedor.
        Invoke-InContainer 'pkill -f "^sleep 30$" || true' | Out-Null
        Start-Sleep -Seconds 1

        # ── H. La verificación falla: vuelta automática ─────────────────────
        Write-Host "==> H. Verificación fallida y vuelta automática" -ForegroundColor Cyan
        # nginx sirve un release fijo en vez de 'current': el rollback mueve current pero lo servido no cambia.
        Invoke-InContainer "sed -i 's#root /var/www/web/current;#root /var/www/web/releases/$r2;#' /etc/nginx/sites-available/web && nginx -s reload" | Out-Null
        Start-Sleep -Seconds 1
        $err = $null
        try { Publish-StaticWeb -RollbackTo $r1 -Apply -AutoApprove 6>$null } catch { $err = $_.Exception.Message }
        Check ($err -match "Se volvió a $([regex]::Escape($r2))") 'reporta que volvió al release en que estaba'
        Check ((Current) -eq $r2) 'current quedó en r2'
        Check ((Get-ServerHistory)[-1] -match "`trevert`t$([regex]::Escape($r1))`t$([regex]::Escape($r2))`t") 'el historial registra la vuelta como revert'
    }
    finally { Pop-Location }
}
catch {
    Fail "excepción: $($_.Exception.Message)"
}
finally {
    Write-Host "==> Limpieza..." -ForegroundColor DarkGray
    docker rm -f $CONTAINER 2>$null | Out-Null
    & ssh-keygen -R $HOSTKEY 2>$null | Out-Null
    Remove-Module macss-devops -ErrorAction SilentlyContinue
    if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue }
}

if ($script:failures -gt 0) {
    Write-Host "FALLARON $script:failures ASERCIONES" -ForegroundColor Red
    exit 1
}
Write-Host 'ALL STATICWEB ROLLBACK CONTAINER TESTS PASSED' -ForegroundColor Green
