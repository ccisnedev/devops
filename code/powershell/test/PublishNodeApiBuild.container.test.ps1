<#
.SYNOPSIS
Publish-NodeApi con build:true de punta a punta (issue #189, ADR 0031): una API TypeScript con un
módulo nativo, compilada en una copia temporal del commit en Linux y desplegada en un contenedor
con sshd, node y pm2, como un usuario sin sudo.

.DESCRIPTION
El proyecto tiene una dependencia nativa de verdad: un addon N-API en C (binding.gyp) que npm ci
compila con node-gyp. En la carpeta del proyecto hay un node_modules "de Windows" (un .node PE), un
dist viejo y un archivo generado, y el .node queda abierto sin compartir durante el despliegue,
como lo deja `npm run dev`: antes, `npm ci` en la carpeta fallaba con EPERM y dejaba node_modules a
medio borrar.

  A. -Plan dice desde qué commit y dónde se arma el artefacto, sin compilar nada.
  B. -Apply despliega: el healthcheck responde el release (health.releaseField) y el resultado del
     addon nativo, que solo carga si es un binario de Linux; el .node del release es ELF; el
     release no lleva el fuente; la carpeta del proyecto quedó idéntica, con el archivo abierto.
  C. Con un cambio sin commitear, -Apply se niega y no toca el servidor; con -AllowDirty despliega
     HEAD, sin el cambio, como <release>-dirty.
  D. El usuario deploy tiene, por nvm, Node 20 (un node falso): el plan muestra los dos node y
     bloquea diciendo qué instalar dónde, y -Apply se niega antes de compilar o subir nada. Con
     runtime.allowNodeMajorMismatch: true, el plan avisa en vez de bloquear.
  E. Sin node en el PATH del usuario deploy: el plan y -Apply bloquean (no se supone la versión).

En A y B el servidor (node:22) y WSL tienen el mismo major de Node.

En Windows el build corre en WSL, como en un despliegue real. Opt-in, como los demás
*.container.test.*: no lo recoge la corrida Pester de CI.

.NOTES
Requiere: docker, ssh, scp, ssh-keygen, git y npm en Windows (para el lockfile), y WSL con node,
npm, python3, make y un compilador de C (node-gyp). npm ci descarga typescript del registro.
Usa el puerto host 22189 y el contenedor d189-nodeapi-build.

Agrega la host key del contenedor a ~/.ssh/known_hosts y, al final, restaura el archivo byte a
byte (no con ssh-keygen -R, que lo reescribe: issue #186).
#>
[CmdletBinding()]
param([int]$SshHostPort = 22189)

$ErrorActionPreference = 'Stop'
$CONTAINER = 'd189-nodeapi-build'
$IMG = 'node:22-bookworm-slim'
$APP = 'demots'
$PORT = 3189
$HOSTKEY = "[127.0.0.1]:$SshHostPort"
$workDir = Join-Path ([IO.Path]::GetTempPath()) "d189-nodeapi-build-$([guid]::NewGuid().ToString('N').Substring(0,8))"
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

function Get-TreeFingerprint([string]$Root) {
    $base = (Resolve-Path -LiteralPath $Root).Path.TrimEnd('\', '/')
    @(Get-ChildItem -LiteralPath $base -Recurse -File -Force |
        Where-Object { $_.FullName.Substring($base.Length) -notmatch '^[\\/]\.git([\\/]|$)' } |
        ForEach-Object { '{0}  {1}' -f ($_.FullName.Substring($base.Length + 1) -replace '\\', '/'), (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash } |
        Sort-Object)
}

foreach ($tool in 'docker', 'ssh', 'scp', 'ssh-keygen', 'git', 'npm', 'wsl', 'tar') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Falta '$tool' en el PATH." }
}

$knownHosts = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.ssh/known_hosts'
$knownHostsBytes = if (Test-Path -LiteralPath $knownHosts) { [IO.File]::ReadAllBytes($knownHosts) } else { $null }
$lock = $null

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
    New-Item -ItemType Directory -Path (Split-Path $knownHosts) -Force | Out-Null
    Add-Content -Path $knownHosts -Value "$HOSTKEY $($hostPub[0]) $($hostPub[1])"
    $hello = & ssh -i $keyPath -p $SshHostPort -o BatchMode=yes deploy@127.0.0.1 'echo READY' 2>&1
    if ($hello -notmatch 'READY') { throw "SSH al contenedor no funciona: $hello" }

    # ── Proyecto: API TypeScript con un addon nativo N-API ─────────────────
    $addon = Join-Path $workDir 'stage/package'
    New-Item -ItemType Directory -Path $addon, (Join-Path $project 'src'), (Join-Path $project 'vendor') -Force | Out-Null
    Set-Content (Join-Path $addon 'package.json') '{"name":"native-hello","version":"1.0.0","main":"index.js","gypfile":true,"scripts":{"install":"node-gyp rebuild"}}'
    Set-Content (Join-Path $addon 'binding.gyp') '{ "targets": [ { "target_name": "hello", "sources": [ "hello.c" ] } ] }'
    Set-Content (Join-Path $addon 'index.js') 'module.exports = require("./build/Release/hello.node");'
    Set-Content (Join-Path $addon 'hello.c') @(
        '#include <node_api.h>'
        'static napi_value Hello(napi_env env, napi_callback_info info) {'
        '  napi_value s;'
        '  napi_create_string_utf8(env, "native-ok", NAPI_AUTO_LENGTH, &s);'
        '  return s;'
        '}'
        'NAPI_MODULE_INIT() {'
        '  napi_value fn;'
        '  napi_create_function(env, "hello", NAPI_AUTO_LENGTH, Hello, NULL, &fn);'
        '  napi_set_named_property(env, exports, "hello", fn);'
        '  return exports;'
        '}'
    )
    Push-Location (Split-Path $addon -Parent)
    try { & tar -czf 'native-hello-1.0.0.tgz' package } finally { Pop-Location }
    Move-Item (Join-Path (Split-Path $addon -Parent) 'native-hello-1.0.0.tgz') (Join-Path $project 'vendor')

    Set-Content (Join-Path $project 'src/main.ts') @(
        'declare const require: any;'
        'declare const process: any;'
        'declare const __dirname: string;'
        'const http = require("http"), fs = require("fs"), path = require("path");'
        'const native = require("native-hello");'
        'const env: Record<string, string> = {};'
        'try { for (const l of fs.readFileSync(".env", "utf8").split(/\r?\n/)) { const m = l.match(/^\s*([A-Za-z_]\w*)\s*=\s*(.*)$/); if (m) env[m[1]] = m[2]; } } catch (e) {}'
        'const port = process.env.PORT || env.PORT || 8080;'
        'let release: string | undefined;'
        'try { release = (fs.readFileSync(path.join(__dirname, "..", "RELEASE"), "utf8").match(/^release=(.*)$/m) || [])[1]; } catch (e) {}'
        'http.createServer((req: any, res: any) => {'
        '  if (req.url === "/health") {'
        '    res.writeHead(200, { "content-type": "application/json" });'
        '    res.end(JSON.stringify({ status: "ok", release, native: native.hello(), platform: process.platform }));'
        '    return;'
        '  }'
        '  res.writeHead(404); res.end();'
        '}).listen(port);'
    )
    Set-Content (Join-Path $project 'tsconfig.json') '{ "compilerOptions": { "target": "ES2020", "module": "commonjs", "outDir": "dist", "rootDir": "src", "strict": true, "types": [] }, "include": ["src"] }'
    Set-Content (Join-Path $project 'package.json') (@(
        '{'
        "  `"name`": `"$APP`", `"version`": `"2.0.0`","
        '  "scripts": { "build": "tsc -p tsconfig.json" },'
        '  "dependencies": { "native-hello": "file:vendor/native-hello-1.0.0.tgz" },'
        '  "devDependencies": { "typescript": "~5.9.0" }'
        '}'
    ) -join "`n")
    Push-Location $project
    try { & npm install --package-lock-only --ignore-scripts --no-audit --no-fund 2>&1 | Out-Null } finally { Pop-Location }
    if (-not (Test-Path (Join-Path $project 'package-lock.json'))) { throw 'No se generó package-lock.json.' }
    Set-Content (Join-Path $project 'publish.yaml') @(
        'runtime:'
        '  processManager: pm2'
        '  build: true'
        '  entrypoint: dist/main.js'
        '  env:'
        '    NODE_ENV: production'
        'health:'
        '  retries: 6'
        '  interval: 1'
        '  releaseField: release'
    )
    Set-Content (Join-Path $project '.gitignore') @('.env', '.env.*', 'node_modules/', 'dist/', 'generated.txt')
    Set-Content (Join-Path $project '.env') @('MACSS_DEPLOY_SSH_ALIAS=contenedor', "PORT=$PORT")
    git -C $project init -q
    git -C $project config core.autocrlf false
    git -C $project add -A
    git -C $project -c user.email=t@example.test -c user.name=t commit -q -m init
    $sha = (git -C $project rev-parse --short HEAD).Trim()
    $r1 = "v2.0.0+$sha"

    # Lo que tiene el desarrollador en su carpeta: node_modules instalado en Windows (un .node PE),
    # un dist viejo y un archivo generado. Nada de esto está versionado.
    $localNode = Join-Path $project 'node_modules/native-hello/build/Release/hello.node'
    New-Item -ItemType Directory -Path (Split-Path $localNode -Parent), (Join-Path $project 'node_modules/.bin'), (Join-Path $project 'dist') -Force | Out-Null
    [IO.File]::WriteAllBytes($localNode, [byte[]](0x4d, 0x5a, 0x90, 0) + [byte[]](1..60))
    Set-Content (Join-Path $project 'node_modules/.bin/tsc') 'local tsc'
    Set-Content (Join-Path $project 'node_modules/.package-lock.json') '{}'
    Set-Content (Join-Path $project 'dist/main.js') 'STALE local build'
    Set-Content (Join-Path $project 'generated.txt') 'generated locally'

    # ── El ~/.ssh/config que lee el cmdlet ──────────────────────────────────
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
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force

    function Current { (Invoke-InContainer "basename `"`$(readlink /opt/app/$APP/current 2>/dev/null)`" 2>/dev/null || true") }

    Push-Location $project
    try {
        # ── A. El plan ──────────────────────────────────────────────────────
        Write-Host "==> A. -Plan" -ForegroundColor Cyan
        $before = Get-TreeFingerprint $project
        $plan = (Publish-NodeApi -Plan 6>&1 | Out-String)
        Check ($plan -match "Origen:\s+commit $sha \(HEAD\), se arma en WSL \(") 'el plan dice el commit y que se arma en WSL'
        Check ($plan -match 'no en /mnt/c') 'y que no es en /mnt/c'
        Check ($plan -match "Copiar el commit $sha \(git archive de HEAD\).*la carpeta del proyecto no se toca") 'el primer paso copia el commit'
        Check ($plan -match 'npm ci \(con devDependencies\) \+ npm run build, y npm ci --omit=dev') 'los pasos de npm'
        Check ($plan -match 'Verificar que exista dist/main\.js y que los \.node sean ELF') 'los chequeos antes de subir'
        Check ($plan -match 'Node:\s+v22\.\d+\.\d+ en WSL \([^)]+\) \(build\), v22\.\d+\.\d+ en el servidor contenedor: mismo major') 'el plan muestra node del build y del servidor, mismo major'
        Check ((@(Get-TreeFingerprint $project) -join "`n") -eq ($before -join "`n")) 'el plan no tocó la carpeta'

        # ── B. El despliegue, con el .node local abierto ────────────────────
        Write-Host "==> B. -Apply con el .node local abierto (como npm run dev)" -ForegroundColor Cyan
        $lock = [IO.File]::Open($localNode, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        $err = $null
        try { $deploy = (Publish-NodeApi -Apply -AutoApprove 6>&1 | Out-String) } catch { $err = $_.Exception.Message }
        finally { $lock.Dispose(); $lock = $null }
        if ($err) { Write-Host $err -ForegroundColor Red }
        Check (-not $err) 'el despliegue terminó sin error'
        Write-Host ($deploy -split "`n" | Where-Object { $_ -match 'Build dir|Native modules|Origen|Artefacto|responde' } | Out-String) -ForegroundColor DarkGray
        Check ($deploy -match 'Build dir: /tmp/') 'compiló en /tmp de WSL'
        Check ($deploy -match 'Node:\s+v22\.\d+\.\d+ en WSL \([^)]+\) \(build\), v22\.\d+\.\d+ en el servidor') 'el resumen del apply muestra los dos node'
        Check ($deploy -match 'Node v22\.\d+\.\d+ \(build\)') 'el script de build verificó el node que compila'
        # node-gyp deja dos copias: build/Release y build/Release/obj.target.
        Check ($deploy -match 'Native modules: [1-9]\d* ELF') 'el chequeo de ELF vio el addon'
        Check ((Current) -eq $r1) "current -> $r1"
        $health = Invoke-InContainer "curl -s http://127.0.0.1:$PORT/health"
        Write-Host "    $health" -ForegroundColor DarkGray
        Check ($health -match [regex]::Escape("`"release`":`"$r1`"")) 'el healthcheck responde el release'
        Check ($health -match '"native":"native-ok"') 'el addon nativo cargó en el servidor'
        Check ($health -match '"platform":"linux"') 'en Linux'
        $magic = Invoke-InContainer "head -c 4 /opt/app/$APP/releases/$r1/node_modules/native-hello/build/Release/hello.node | od -An -tx1 | tr -d ' \n'"
        Check ($magic -eq '7f454c46') "el .node del release es ELF ($magic)"
        $files = Invoke-InContainer "cd /opt/app/$APP/releases/$r1 && ls -A"
        Check (($files -contains 'dist') -and ($files -contains 'node_modules') -and ($files -contains 'package.json')) 'el release lleva dist, node_modules y package.json'
        Check (-not ($files -contains 'src') -and -not ($files -contains 'tsconfig.json')) 'y no el fuente'
        Check ((Invoke-InContainer "test -d /opt/app/$APP/releases/$r1/node_modules/typescript && echo si || echo no") -eq 'no') 'sin devDependencies'
        Check ((Invoke-InContainer "grep -c STALE /opt/app/$APP/releases/$r1/dist/main.js || true") -eq '0') 'el dist del release es el compilado, no el local'
        $after = Get-TreeFingerprint $project
        Check (($after -join "`n") -eq ($before -join "`n")) 'la carpeta del proyecto quedó idéntica (node_modules, dist, generados)'
        Check ([IO.File]::ReadAllBytes($localNode)[0] -eq 0x4d) 'el .node local sigue siendo el de Windows'

        # ── C. Árbol sucio ──────────────────────────────────────────────────
        Write-Host "==> C. Árbol sucio" -ForegroundColor Cyan
        Add-Content (Join-Path $project 'src/main.ts') '// cambio sin commitear'
        $err = $null
        try { Publish-NodeApi -Apply -AutoApprove 6>$null | Out-Null } catch { $err = $_.Exception.Message }
        Check ($err -match 'cambios sin commitear' -and $err -match '-AllowDirty') "sin -AllowDirty se niega ($err)"
        Check ((Current) -eq $r1) 'current no se movió'
        $err = $null
        try { $dirtyOut = (Publish-NodeApi -Apply -AutoApprove -AllowDirty 6>&1 3>&1 | Out-String) } catch { $err = $_.Exception.Message }
        Check (-not $err) "con -AllowDirty despliega ($err)"
        Check ($dirtyOut -match 'no van en el release') 'y avisa que los cambios no van'
        Check ((Current) -eq "$r1-dirty") "current -> $r1-dirty"
        Check ((Invoke-InContainer "grep -c 'cambio sin commitear' /opt/app/$APP/releases/$r1-dirty/dist/main.js || true") -eq '0') 'el release es HEAD, sin el cambio'

        # ── D. Otro major de Node en el servidor ────────────────────────────
        # El usuario deploy tiene un nvm cuyo node por defecto es Node 20 (un nvm.sh de prueba que
        # antepone un node falso al PATH, como hace nvm). Es el node con el que arrancaría la app.
        Write-Host "==> D. Node 20 en el servidor (nvm), Node 22 en WSL" -ForegroundColor Cyan
        git -C $project checkout -q -- src/main.ts
        Add-Content (Join-Path $project 'src/main.ts') '// r2'
        git -C $project -c user.email=t@example.test -c user.name=t commit -q -am r2
        $r2 = "v2.0.0+$((git -C $project rev-parse --short HEAD).Trim())"
        Invoke-InContainer @'
mkdir -p /home/deploy/.nvm /home/deploy/.fakenode/bin
printf '#!/bin/sh\necho v20.0.0\n' > /home/deploy/.fakenode/bin/node
chmod +x /home/deploy/.fakenode/bin/node
echo 'export PATH="/home/deploy/.fakenode/bin:$PATH"' > /home/deploy/.nvm/nvm.sh
chown -R deploy:deploy /home/deploy/.nvm /home/deploy/.fakenode
'@ | Out-Null
        $planD = (Publish-NodeApi -Plan 6>&1 | Out-String)
        Write-Host ($planD -split "`n" | Where-Object { $_ -match 'Node:|BLOQUEANTE: Node' } | Out-String) -ForegroundColor DarkGray
        Check ($planD -match 'Node:\s+v22\.\d+\.\d+ en WSL \([^)]+\) \(build\), v20\.0\.0 en el servidor contenedor') 'el plan muestra Node 22 en WSL y Node 20 en el servidor (el de nvm)'
        Check ($planD -match 'BLOQUEANTE: Node 22 en WSL') 'el plan lo marca como bloqueante'
        Check ($planD -match 'Instale Node 20 en WSL') 'y dice qué major instalar dónde'
        $releasesAntes = Invoke-InContainer "ls /opt/app/$APP/releases"
        $applyD = (& { try { Publish-NodeApi -Apply -AutoApprove 6>&1 } catch { "EXCEPCION: $($_.Exception.Message)" } } | Out-String)
        $err = if ($applyD -match 'EXCEPCION: (.+)') { $Matches[1] } else { $null }
        Check ($err -match 'no despliega' -and $err -match 'Instale Node 20') "-Apply se niega ($err)"
        Check ($applyD -match 'Node:\s+v22\.\d+\.\d+ en WSL \([^)]+\) \(build\), v20\.0\.0 en el servidor') 'el resumen del apply muestra los dos node'
        Check ($applyD -notmatch 'Armando el artefacto|Build dir') 'sin compilar'
        Check ((Invoke-InContainer "test -e '/tmp/$APP-$r2.tar.gz' && echo si || echo no") -eq 'no') 'sin subir el tarball'
        Check (((Invoke-InContainer "ls /opt/app/$APP/releases") -join ',') -eq ($releasesAntes -join ',')) "sin release nuevo ($r2 no está)"
        Check ((Current) -eq "$r1-dirty") 'current no se movió'

        # El opt-out explícito: el plan avisa en vez de bloquear.
        (Get-Content (Join-Path $project 'publish.yaml')) -replace '^  build: true$', "  build: true`n  allowNodeMajorMismatch: true" |
            Set-Content (Join-Path $project 'publish.yaml')
        git -C $project -c user.email=t@example.test -c user.name=t commit -q -am optout
        $planOpt = (Publish-NodeApi -Plan 6>&1 | Out-String)
        Check ($planOpt -match 'AVISO:\s+Node 22 en WSL .*allowNodeMajorMismatch: true') 'con runtime.allowNodeMajorMismatch: true, el plan avisa'
        Check ($planOpt -notmatch 'BLOQUEANTE: Node') 'y no bloquea'

        # ── E. Sin node para el usuario deploy ──────────────────────────────
        Write-Host "==> E. El servidor no tiene node en el PATH del usuario" -ForegroundColor Cyan
        Invoke-InContainer "echo 'export PATH=/usr/bin:/bin' > /home/deploy/.nvm/nvm.sh" | Out-Null
        $planE = (Publish-NodeApi -Plan 6>&1 | Out-String)
        Check ($planE -match 'Node:\s+v22\.\d+\.\d+ en WSL \([^)]+\) \(build\), desconocido en el servidor') 'el plan muestra la versión del servidor como desconocida'
        Check ($planE -match 'BLOQUEANTE: No se pudo determinar la versión de Node\.js en el servidor contenedor para el usuario deploy') 'y bloquea, aun con el opt-out'
        $err = $null
        try { Publish-NodeApi -Apply -AutoApprove 6>$null | Out-Null } catch { $err = $_.Exception.Message }
        Check ($err -match 'No se pudo determinar la versión de Node') "-Apply se niega ($err)"
        Check ((Current) -eq "$r1-dirty") 'current no se movió'
        Invoke-InContainer 'rm -rf /home/deploy/.nvm /home/deploy/.fakenode' | Out-Null
    } finally {
        Pop-Location
    }
}
finally {
    if ($lock) { $lock.Dispose() }
    Write-Host "==> Limpieza..." -ForegroundColor DarkGray
    $env:USERPROFILE = $userProfilePrevio
    docker rm -f $CONTAINER 2>$null | Out-Null
    if ($null -ne $knownHostsBytes) { [IO.File]::WriteAllBytes($knownHosts, $knownHostsBytes) }
    elseif (Test-Path -LiteralPath $knownHosts) { Remove-Item -LiteralPath $knownHosts -Force }
    if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue }
}

if ($script:failures -gt 0) {
    Write-Host "FALLARON $script:failures ASERCIONES" -ForegroundColor Red
    exit 1
}
Write-Host 'ALL NODEAPI BUILD CONTAINER TESTS PASSED' -ForegroundColor Green
