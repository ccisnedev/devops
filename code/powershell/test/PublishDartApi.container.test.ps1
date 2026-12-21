<#
.SYNOPSIS
Publish-DartApi de punta a punta: compilacion cruzada real, sshd real, pm2 real (ADR 0022).

.DESCRIPTION
Ejecuta el cmdlet COMPLETO (-Plan y -Apply) contra un servidor SSH en un contenedor, con un
proyecto Dart de verdad que depende de un paquete por ruta (../shared_pkg). Es lo unico que
prueba juntas las piezas que las pruebas unitarias separan: el SDK de Dart compilando para Linux
desde este equipo, el paquete, la subida por scp, la instalacion, pm2 sin interprete con cwd =
current, y el health en {basePath}/health.

Escenarios sobre el mismo servidor:

  A. -Plan                       -> SDK, destino, release, health URL; no cambia nada
  B. -Apply                      -> release instalada, ELF ejecutable, pm2 none/cwd, .env sin
                                    MACSS_DEPLOY_*, la app lee su .env y compila APP_VERSION
  C. Arbol sucio sin -AllowDirty -> falla antes de compilar
  D. Segunda version             -> release nueva y current se mueve
  E. basePath equivocado         -> el health falla, con health.retries/interval, y dice como ver logs

.NOTES
Requiere: docker, ssh, scp, ssh-keygen, git, tar y Dart >= 3.8 (si falta, se omite). Usa el
puerto host 22024. Igual que PublishNodeApiSinEnvFile.container.test.ps1, sustituye USERPROFILE
por un directorio temporal para declarar su propio alias, y agrega/quita una entrada en
known_hosts.
#>
[CmdletBinding()]
param(
    [int]$SshHostPort = 22024
)

$ErrorActionPreference = 'Stop'

foreach ($tool in 'docker', 'ssh', 'scp', 'ssh-keygen', 'git', 'tar', 'dart') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        Write-Host "SKIP: falta '$tool' en el PATH; se omite la prueba de Publish-DartApi." -ForegroundColor Yellow
        exit 0
    }
}
. "$PSScriptRoot\..\Private\DartApiHelpers.ps1"
. "$PSScriptRoot\..\Private\PublishHelpers.ps1"
. "$PSScriptRoot\..\Private\NodeServiceProbe.ps1"
$sdk = Get-DartSdkStatus
if (-not $sdk.Ok) {
    Write-Host "SKIP: $($sdk.Text)" -ForegroundColor Yellow
    exit 0
}

$CONTAINER = 'macss-dartapi-test'
$IMG = 'node:22-bookworm-slim'
$APP = 'myapi'
$PUERTO = 3996
$HOSTKEY = "[127.0.0.1]:$SshHostPort"

$workDir = Join-Path ([IO.Path]::GetTempPath()) "dartapi-e2e-$([guid]::NewGuid().ToString('N').Substring(0,8))"
$keyPath = Join-Path $workDir 'id_ed25519'
$homeFalso = Join-Path $workDir 'home'
$repo = Join-Path $workDir 'repo'
$proyecto = Join-Path $repo 'api'
$shared = Join-Path $repo 'shared_pkg'

$script:failures = 0
function Fail($msg) { Write-Host "  FALLO: $msg" -ForegroundColor Red; $script:failures++ }
function Pass($msg) { Write-Host "  ok: $msg" -ForegroundColor Green }

function Invoke-InContainer([string]$Script) {
    $lf = ($Script -replace "`r`n", "`n") -replace "`r", "`n"
    $out = docker exec $CONTAINER bash -c $lf
    if ($LASTEXITCODE -ne 0) { throw "docker exec falló (exit $LASTEXITCODE): $lf" }
    return $out
}

# Todo lo que dijo el cmdlet, haya terminado bien o no.
function Invoke-Dart {
    param([scriptblock]$Action)
    $salida = & { try { & $Action *>&1 } catch { "EXCEPCION: $($_.Exception.Message)" } }
    return (@($salida) | ForEach-Object { "$_" }) -join "`n"
}

function Save-Pubspec([string]$Version) {
    Set-Content -LiteralPath (Join-Path $proyecto 'pubspec.yaml') -Value @(
        'name: MyApi', "version: $Version", 'environment:', '  sdk: ^3.8.0',
        'dependencies:', '  shared_pkg:', '    path: ../shared_pkg')
}

function Save-PublishYaml([string]$BasePath) {
    Set-Content -LiteralPath (Join-Path $proyecto 'publish.yaml') -Value @(
        "name: $APP", 'runtime:', '  processManager: pm2', 'api:', "  basePath: $BasePath",
        'health:', '  retries: 2', '  interval: 1')
}

function Save-Commit([string]$Message) {
    git -C $repo add -A 2>&1 | Out-Null
    git -C $repo commit -q -m $Message 2>&1 | Out-Null
}

$userProfilePrevio = $env:USERPROFILE
$aliasPrevio = $env:MACSS_DEPLOY_SSH_ALIAS
$cwdPrevio = (Get-Location).Path

try {
    New-Item -ItemType Directory -Path $workDir, $homeFalso, $proyecto, (Join-Path $proyecto 'bin'), (Join-Path $shared 'lib') -Force | Out-Null

    # ── 1. Servidor SSH con pm2 y curl ─────────────────────────────────────
    docker rm -f $CONTAINER 2>$null | Out-Null
    Write-Host "==> Arrancando servidor SSH + pm2 ($IMG) en 127.0.0.1:$SshHostPort..." -ForegroundColor Cyan
    docker run -d --name $CONTAINER -p "${SshHostPort}:22" $IMG sleep infinity | Out-Null
    Invoke-InContainer 'apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server curl >/dev/null && npm install -g pm2 >/dev/null 2>&1' | Out-Null

    & ssh-keygen -t ed25519 -N '' -f $keyPath -q
    Invoke-InContainer 'mkdir -p /run/sshd /root/.ssh && chmod 700 /root/.ssh' | Out-Null
    docker cp "$keyPath.pub" "${CONTAINER}:/root/.ssh/authorized_keys" | Out-Null
    Invoke-InContainer 'chmod 600 /root/.ssh/authorized_keys && chown root:root /root/.ssh/authorized_keys' | Out-Null
    docker exec -d $CONTAINER /usr/sbin/sshd -D
    Start-Sleep -Seconds 2

    $hostParts = ((docker exec $CONTAINER cat /etc/ssh/ssh_host_ed25519_key.pub) -split '\s+')
    $knownHosts = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.ssh/known_hosts'
    New-Item -ItemType Directory -Path (Split-Path $knownHosts) -Force | Out-Null
    Add-Content -Path $knownHosts -Value "$HOSTKEY $($hostParts[0]) $($hostParts[1])"

    $hello = & ssh -i $keyPath -p $SshHostPort -o BatchMode=yes root@127.0.0.1 'echo READY; command -v pm2' 2>&1
    $hello = "$($hello -join ' ')"
    if ($hello -notmatch 'READY' -or $hello -notmatch 'pm2') { throw "SSH al contenedor o pm2 no funcionan: $hello" }
    Write-Host "    sshd listo, pm2 disponible en la sesion no interactiva." -ForegroundColor Green

    # ── 2. ~/.ssh/config falso ─────────────────────────────────────────────
    New-Item -ItemType Directory -Path (Join-Path $homeFalso '.ssh') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $homeFalso '.ssh/config') -Value @(
        "Host contenedor", "    HostName 127.0.0.1", "    User root", "    Port $SshHostPort", "    IdentityFile $keyPath")
    $env:USERPROFILE = $homeFalso

    # ── 3. Proyecto Dart real con una dependencia por ruta ─────────────────
    Set-Content -LiteralPath (Join-Path $shared 'pubspec.yaml') -Value @('name: shared_pkg', 'version: 0.0.1', 'environment:', '  sdk: ^3.8.0')
    Set-Content -LiteralPath (Join-Path $shared 'lib/shared_pkg.dart') -Value "String sharedName() => 'shared-ok';"

    Save-Pubspec '1.2.3'
    Set-Content -LiteralPath (Join-Path $proyecto 'bin/server.dart') -Value @'
import 'dart:io';
import 'package:shared_pkg/shared_pkg.dart';

const appVersion = String.fromEnvironment('APP_VERSION', defaultValue: 'dev');

Future<void> main() async {
  final env = <String, String>{};
  final f = File('.env');
  if (f.existsSync()) {
    for (final l in f.readAsLinesSync()) {
      final i = l.indexOf('=');
      if (i > 0 && !l.startsWith('#')) env[l.substring(0, i).trim()] = l.substring(i + 1).trim();
    }
  }
  final port = int.parse(env['PORT'] ?? '8080');
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
  await for (final r in server) {
    if (r.uri.path == '/api/health') {
      r.response
        ..headers.contentType = ContentType.json
        ..write('{"status":"ok","version":"$appVersion","greeting":"${env['GREETING']}","shared":"${sharedName()}","deploy":"${env['MACSS_DEPLOY_SSH_ALIAS']}"}');
    } else {
      r.response.statusCode = 404;
    }
    await r.response.close();
  }
}
'@
    Save-PublishYaml '/api'
    Set-Content -LiteralPath (Join-Path $proyecto '.env.production') -Value @(
        'MACSS_DEPLOY_SSH_ALIAS=contenedor', "PORT=$PUERTO", 'GREETING=hola')
    Set-Content -LiteralPath (Join-Path $repo '.gitignore') -Value @('.env*', '.dart_tool/', 'pubspec.lock')

    git -C $repo init -q 2>&1 | Out-Null
    git -C $repo config user.email 't@example.com'
    git -C $repo config user.name 't'
    git -C $repo config commit.gpgsign false
    Save-Commit 'init'
    $sha = (git -C $repo rev-parse --short HEAD).Trim()

    Import-Module "$PSScriptRoot\..\macss-devops.psd1" -Force
    Remove-Item Env:MACSS_DEPLOY_SSH_ALIAS -ErrorAction SilentlyContinue
    Set-Location $proyecto

    # ── A. -Plan ───────────────────────────────────────────────────────────
    Write-Host "==> A. -Plan" -ForegroundColor Cyan
    $a = Invoke-Dart { Publish-DartApi -Plan -EnvFile .env.production }
    if ($a -match 'EXCEPCION') { Fail "A/el plan no completo:`n$a" }
    else { Pass 'A/el plan completo' }
    if ($a -match "OK: Dart \d+\.\d+\.\d+") { Pass 'A/muestra el resultado de la compuerta del SDK' } else { Fail "A/sin SDK:`n$a" }
    if ($a -match [regex]::Escape("v1.2.3+$sha")) { Pass 'A/release v1.2.3+sha' } else { Fail "A/release:`n$a" }
    if ($a -match 'Proyecto:\s+myapi') { Pass 'A/usa el name: de publish.yaml (minusculas), no MyApi' } else { Fail "A/nombre:`n$a" }
    if ($a -match 'contenedor') { Pass 'A/destino desde el env file' } else { Fail "A/destino:`n$a" }
    if ($a -match [regex]::Escape("http://127.0.0.1:$PUERTO/api/health")) { Pass 'A/health URL con basePath' } else { Fail "A/health URL:`n$a" }
    if ($a -match 'primer deploy') { Pass 'A/primer deploy' } else { Fail "A/primer deploy:`n$a" }
    $existe = Invoke-InContainer "test -e /opt/app/$APP && echo SI || echo NO"
    if ("$existe".Trim() -eq 'NO') { Pass 'A/el plan no creo nada en el servidor' } else { Fail 'A/el plan modifico el servidor' }

    # ── B. -Apply ──────────────────────────────────────────────────────────
    Write-Host "==> B. -Apply (compila, sube, instala, pm2, health)" -ForegroundColor Cyan
    $b = Invoke-Dart { Publish-DartApi -Apply -EnvFile .env.production -AutoApprove }
    if ($b -match 'Deploy completado') { Pass 'B/deploy completado' } else { Fail "B/no completo:`n$b" }

    $rel = "v1.2.3+$sha"
    $r = Invoke-InContainer @"
D=/opt/app/$APP/releases/$rel
echo CURRENT=`$(readlink /opt/app/$APP/current)
echo HEAD4=`$(head -c4 `$D/bin/server | od -An -tx1 | tr -d ' ')
test -x `$D/bin/server && echo EXEC=1 || echo EXEC=0
echo ENVMODE=`$(stat -c %a `$D/.env)
grep -c MACSS_DEPLOY `$D/.env || true
curl -s http://127.0.0.1:$PUERTO/api/health
echo
pm2 jlist | node -e 'for (const p of JSON.parse(require("fs").readFileSync(0))) if (p.name === "$APP") console.log("PM2=" + p.pm2_env.exec_interpreter + " " + p.pm2_env.pm_cwd + " " + p.pm2_env.status)'
"@
    $r = "$($r -join "`n")"
    if ($r -match "CURRENT=/opt/app/$APP/releases/\S*$([regex]::Escape($rel))") { Pass 'B/current -> release' } else { Fail "B/current:`n$r" }
    if ($r -match 'HEAD4=7f454c46') { Pass 'B/bin/server es un ELF' } else { Fail "B/ELF:`n$r" }
    if ($r -match 'EXEC=1') { Pass 'B/bin/server ejecutable' } else { Fail "B/exec:`n$r" }
    if ($r -match 'ENVMODE=600') { Pass 'B/.env 600' } else { Fail "B/.env modo:`n$r" }
    if ($r -match '(?m)^0$') { Pass 'B/.env sin MACSS_DEPLOY_*' } else { Fail "B/.env con MACSS_DEPLOY:`n$r" }
    if ($r -match '"version":"1.2.3"') { Pass 'B/APP_VERSION compilada' } else { Fail "B/APP_VERSION:`n$r" }
    if ($r -match '"greeting":"hola"') { Pass 'B/la app leyo su .env del directorio de trabajo' } else { Fail "B/.env cwd:`n$r" }
    if ($r -match '"shared":"shared-ok"') { Pass 'B/la dependencia por ruta se compilo' } else { Fail "B/path dep:`n$r" }
    if ($r -match '"deploy":"null"') { Pass 'B/MACSS_DEPLOY_SSH_ALIAS no llega a la app' } else { Fail "B/deploy key:`n$r" }
    if ($r -match "PM2=none /opt/app/$APP/current online") { Pass 'B/pm2: interpreter none, cwd = current, online' } else { Fail "B/pm2:`n$r" }

    # ── C. Arbol sucio ─────────────────────────────────────────────────────
    Write-Host "==> C. Arbol sucio sin -AllowDirty" -ForegroundColor Cyan
    Set-Content -LiteralPath (Join-Path $proyecto 'wip.txt') -Value 'x'
    $c = Invoke-Dart { Publish-DartApi -Apply -EnvFile .env.production -AutoApprove }
    if ($c -match 'EXCEPCION' -and $c -match '-AllowDirty' -and $c -notmatch 'Compilando') { Pass 'C/falla antes de compilar y nombra -AllowDirty' } else { Fail "C/:`n$c" }
    $pl = Invoke-Dart { Publish-DartApi -Plan -EnvFile .env.production }
    if ($pl -notmatch 'EXCEPCION' -and $pl -match 'sucio') { Pass 'C/-Plan no se niega: lo muestra' } else { Fail "C/plan sucio:`n$pl" }
    Remove-Item -LiteralPath (Join-Path $proyecto 'wip.txt')

    # ── D. Segunda version ─────────────────────────────────────────────────
    Write-Host "==> D. Version 1.2.4" -ForegroundColor Cyan
    Save-Pubspec '1.2.4'
    Save-Commit 'bump'
    $sha2 = (git -C $repo rev-parse --short HEAD).Trim()
    $d = Invoke-Dart { Publish-DartApi -Apply -EnvFile .env.production -AutoApprove }
    if ($d -match 'Deploy completado') { Pass 'D/segundo deploy completo' } else { Fail "D/:`n$d" }
    $r2 = (Invoke-InContainer "readlink /opt/app/$APP/current; curl -s http://127.0.0.1:$PUERTO/api/health; echo; ls /opt/app/$APP/releases | wc -l") -join "`n"
    if ($r2 -match [regex]::Escape("v1.2.4+$sha2") -and $r2 -match '"version":"1.2.4"') { Pass 'D/current y la app sirven 1.2.4' } else { Fail "D/:`n$r2" }
    if ($r2 -match '(?m)^2$') { Pass 'D/las dos releases conviven (rollback posible)' } else { Fail "D/releases:`n$r2" }

    # ── E. Health falla ────────────────────────────────────────────────────
    Write-Host "==> E. basePath equivocado: el health falla" -ForegroundColor Cyan
    Save-PublishYaml '/mal'
    Save-Commit 'basepath'
    $t0 = Get-Date
    $e = Invoke-Dart { Publish-DartApi -Apply -EnvFile .env.production -AutoApprove }
    if ($e -match 'EXCEPCION' -and $e -match 'Healthcheck falló' -and $e -match 'pm2 logs myapi') { Pass 'E/falla con el health y dice como ver los logs' } else { Fail "E/:`n$e" }
    if ($e -match 'de 2 intentos') { Pass 'E/respeta health.retries=2' } else { Fail "E/retries:`n$e" }
}
finally {
    Set-Location $cwdPrevio
    Write-Host "==> Limpieza..." -ForegroundColor DarkGray
    docker rm -f $CONTAINER 2>$null | Out-Null
    & ssh-keygen -R $HOSTKEY 2>$null | Out-Null
    if ($userProfilePrevio) { $env:USERPROFILE = $userProfilePrevio }
    if ($aliasPrevio) { $env:MACSS_DEPLOY_SSH_ALIAS = $aliasPrevio }
    else { Remove-Item Env:MACSS_DEPLOY_SSH_ALIAS -ErrorAction SilentlyContinue }
    if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue }
}

if ($script:failures -gt 0) {
    Write-Host "FALLARON $script:failures ASERCIONES" -ForegroundColor Red
    exit 1
}
Write-Host 'ALL PUBLISH-DARTAPI E2E TESTS PASSED' -ForegroundColor Green
