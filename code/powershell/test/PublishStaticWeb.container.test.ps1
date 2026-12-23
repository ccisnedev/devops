<#
.SYNOPSIS
Publish-StaticWeb de punta a punta (ADR 0023): el cmdlet real contra un contenedor con sshd y nginx.

.DESCRIPTION
PublishStaticWeb.e2e.container.test.sh prueba los scripts del servidor por separado. Aquí se
ejecuta el CMDLET exportado por el módulo, con su -Plan y su -Apply, sobre un proyecto git real:

Se despliega como un usuario SIN sudo (ADR 0023 §7):

  0. Sin la preparación única, -Plan muestra dos bloqueantes (carpeta y site de nginx) con los
     comandos que debe ejecutar un administrador, y -Apply se detiene antes de compilar.
  A. -Plan no cambia nada en el servidor y guarda el reporte.
  B. -Apply compila con las variables del env file (sin las MACSS_*), publica v{versión}+{commit},
     crea el site en modo 'files' y verifica el release servido.
  C. Un árbol sucio hace fallar -Apply; con -AllowDirty publica un release '-dirty'.
  D. Un segundo -Apply del mismo commit avisa en el plan y reemplaza el release.

Opt-in: no lo recoge la corrida Pester de CI (igual que los *.container.test.*).

.NOTES
Requiere: docker, ssh, scp, ssh-keygen, git. Usa el puerto host 22023.
Read-SSHConfig se reemplaza dentro del módulo para apuntar al contenedor sin tocar ~/.ssh/config.
La host key se registra en known_hosts y se elimina al final (ver PublishFlutterWebPlan.container.test.ps1).
#>
[CmdletBinding()]
param([int]$SshHostPort = 22023)

$ErrorActionPreference = 'Stop'
$CONTAINER = 'macss-staticweb-test'
$IMG = 'debian:bookworm-slim'
$HOSTKEY = "[127.0.0.1]:$SshHostPort"
$workDir = Join-Path ([IO.Path]::GetTempPath()) "staticweb-ctr-$([guid]::NewGuid().ToString('N').Substring(0,8))"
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
        'Set-Content out/casos.html "<html>casos</html>"'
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

    Push-Location $project
    try {
        # ── 0. Sin preparación: bloqueantes claros ──────────────────────────
        Write-Host "==> 0. Sin la preparación única" -ForegroundColor Cyan
        $err = $null
        try { Publish-StaticWeb -Apply -AutoApprove *> $null } catch { $err = $_.Exception.Message }
        Check ($err -match '2 problema') '-Apply se detiene con 2 bloqueantes'
        Check ($err -match [regex]::Escape('sudo install -d -o "deploy" -g "deploy" -m 755 /var/www/web')) 'el bloqueante de la carpeta da el comando'
        Check ($err -match 'crearlo requiere sudo') 'el bloqueante del site explica que requiere sudo'
        Check ((Invoke-InContainer 'test -e /var/www/web && echo SI || echo NO') -eq 'NO') 'no se instaló nada'

        # La preparación única, como la haría un administrador con su sudo. El root vive en un snippet
        # incluido y el listen lleva la IP: el plan debe seguir el include y leer el puerto final.
        Invoke-InContainer @'
install -d -o deploy -g deploy -m 755 /var/www/web
mkdir -p /etc/nginx/snippets
cat > /etc/nginx/snippets/web-static.conf <<"NGX"
root /var/www/web/current;
error_page 404 /404.html;
location / { try_files $uri $uri.html $uri/ =404; }
NGX
cat > /etc/nginx/sites-available/web <<"NGX"
server {
    listen 127.0.0.1:8090;
    include snippets/web-static.conf;
}
NGX
ln -s /etc/nginx/sites-available/web /etc/nginx/sites-enabled/web && nginx -t && nginx -s reload
'@ | Out-Null

        # ── A. -Plan no cambia nada ─────────────────────────────────────────
        Write-Host "==> A. -Plan" -ForegroundColor Cyan
        $planOut = (Publish-StaticWeb -Plan 6>&1 | Out-String)
        Check ($planOut -match 'config existe' -and $planOut -notmatch 'no sirve desde') 'el plan ve el root dentro del snippet incluido'
        Check ($planOut -match '8090 \(coincide con el site\)') 'el plan lee el puerto de listen 127.0.0.1:8090'
        Check ((Invoke-InContainer 'ls -A /var/www/web | wc -l') -eq '0') '-Plan no creó nada en el servidor'
        Check ((Get-ChildItem (Join-Path $project '.macss') -Recurse -Filter *.md -ErrorAction SilentlyContinue).Count -ge 1) '-Plan guardó el reporte'

        # ── B. -Apply ──────────────────────────────────────────────────────
        Write-Host "==> B. -Apply" -ForegroundColor Cyan
        Publish-StaticWeb -Apply -AutoApprove
        Check ((Invoke-InContainer 'readlink /var/www/web/current') -eq "/var/www/web/releases/$release") "current -> $release"
        $index = Invoke-InContainer 'curl -s http://127.0.0.1:8090/'
        Check ($index -match 'api=https://api\.example\.test') 'el build recibió la variable del env file'
        Check ($index -notmatch 'alias=contenedor') 'el build no recibió MACSS_DEPLOY_SSH_ALIAS'
        Check ((Invoke-InContainer 'curl -s http://127.0.0.1:8090/macss-release.json') -match [regex]::Escape("`"release`":`"$release`"")) 'macss-release.json declara el release'
        Check ((Invoke-InContainer 'curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:8090/casos') -eq '200') '/casos -> casos.html'
        Check ((Invoke-InContainer 'curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:8090/nada') -eq '404') 'lo inexistente -> 404'
        Check ((Invoke-InContainer 'stat -c %U /var/www/web/current/index.html') -eq 'deploy') 'los archivos son del usuario de despliegue, publicado sin sudo'
        Check ([string]::IsNullOrEmpty($env:DEMO_API_URL)) 'la variable del build no quedó en la sesión'

        # ── C. Árbol sucio ─────────────────────────────────────────────────
        Write-Host "==> C. Árbol sucio" -ForegroundColor Cyan
        Add-Content (Join-Path $project 'build.ps1') '# cambio sin commitear'
        $err = $null
        try { Publish-StaticWeb -Apply -AutoApprove } catch { $err = $_.Exception.Message }
        Check ($err -match 'AllowDirty') '-Apply con árbol sucio falla nombrando -AllowDirty'
        Publish-StaticWeb -Apply -AutoApprove -AllowDirty 3>$null
        Check ((Invoke-InContainer 'readlink /var/www/web/current') -eq "/var/www/web/releases/$release-dirty") 'con -AllowDirty publica el release -dirty'
        git -C $project checkout -q -- build.ps1

        # ── D. Mismo commit otra vez ───────────────────────────────────────
        Write-Host "==> D. Mismo release otra vez" -ForegroundColor Cyan
        Publish-StaticWeb -Apply -AutoApprove
        Check ((Invoke-InContainer 'readlink /var/www/web/current') -eq "/var/www/web/releases/$release") "current vuelve a $release"
        Check ((Invoke-InContainer 'ls /var/www/web/releases | wc -l') -eq '2') 'se conservan los dos releases'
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
Write-Host 'ALL STATICWEB CMDLET CONTAINER TESTS PASSED' -ForegroundColor Green
