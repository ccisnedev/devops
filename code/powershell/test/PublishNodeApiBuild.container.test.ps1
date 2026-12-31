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
     bloquea diciendo qué instalar dónde, y -Apply se niega antes de compilar o subir nada. No
     hay opt-out.
  E. Sin node en el PATH del usuario deploy: el plan y -Apply bloquean (no se supone la versión).

Con pnpm (issue #191, ADR 0034), un workspace: el lockfile, pnpm-workspace.yaml y un parche en la
raíz, la API en apps/api, que depende de un paquete interno por workspace:*, de una dependencia
parcheada y de un addon N-API que se instala de un registro local (pnpm deploy no compila addons
que vienen de un file: ni de un paquete del workspace). La carpeta de la API tiene su propio
node_modules "de Windows", un dist viejo y un archivo generado, y el .node queda abierto.

  F. -Plan dice el commit, que se archiva el repositorio entero, el componente, pnpm, su versión y
     el archivo que la declara, y los comandos de pnpm.
  G. -Apply despliega: el log muestra `pnpm -v` igual al declarado; el healthcheck responde con el
     paquete interno, el código parcheado y el addon nativo; el .node del release es ELF; ningún
     symlink del release sale de él; la carpeta del repositorio quedó idéntica.
  H. Con el lockfile desactualizado, -Apply falla en el build con el mensaje de pnpm, sin subir nada.
  I. Con un cambio sin commitear fuera del componente, -Apply se niega sin conectarse; con
     -AllowDirty despliega HEAD como <release>-dirty.
  J. Con "packageManager": "yarn@...", el plan bloquea nombrando el archivo y el campo, y -Apply se
     niega sin armar, conectarse ni subir nada.

En A, B y G el servidor (node:22) y WSL tienen el mismo major de Node.

En Windows el build corre en WSL, como en un despliegue real. Opt-in, como los demás
*.container.test.*: no lo recoge la corrida Pester de CI.

.NOTES
Requiere: docker, ssh, scp, ssh-keygen, git y npm en Windows (para el lockfile), y WSL con node,
npm, python3, make y un compilador de C (node-gyp). npm ci descarga typescript del registro, y la
parte de pnpm descarga pnpm y dos paquetes. Usa el puerto host 22189, el contenedor
d189-nodeapi-build (-SshHostPort y -ContainerName los cambian) y, en WSL, el puerto 48191 para el
registro local.

ssh y scp usan un known_hosts propio de la prueba (funciones ssh y scp en el ámbito del módulo,
como en PublishStaticWebPrune.container.test.ps1): ~/.ssh no se toca. Las mismas funciones cuentan
las conexiones, para probar que -Apply se niega antes de conectarse o subir.
#>
[CmdletBinding()]
param([int]$SshHostPort = 22189, [string]$ContainerName = 'd189-nodeapi-build')

$ErrorActionPreference = 'Stop'
$CONTAINER = $ContainerName
$IMG = 'node:22-bookworm-slim'
$APP = 'demots'
$PORT = 3189
$WSAPP = 'wsapi'
$WSPORT = 3191
$PNPM = '10.34.10'
$REGISTRY_PORT = 48191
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

$lock = $null
$registry = $null
$registryPidFile = Join-Path $workDir 'registry.pid'
$distro = $null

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
install -d -o deploy -g deploy -m 755 /opt/app /opt/app/$APP /opt/app/$WSAPP
"@ | Out-Null

    & ssh-keygen -t ed25519 -N '' -f $keyPath -q
    docker cp "$keyPath.pub" "${CONTAINER}:/home/deploy/.ssh/authorized_keys" | Out-Null
    Invoke-InContainer 'chmod 600 /home/deploy/.ssh/authorized_keys && chown -R deploy:deploy /home/deploy/.ssh' | Out-Null
    docker exec -d $CONTAINER /usr/sbin/sshd -D
    Start-Sleep -Seconds 2
    # Un known_hosts propio de la prueba, con todas las llaves del servidor.
    $knownHosts = Join-Path $workDir 'known_hosts'
    Set-Content -Path $knownHosts -Value @(docker exec $CONTAINER bash -c 'cat /etc/ssh/ssh_host_*_key.pub' |
        ForEach-Object { $f = $_ -split '\s+'; "$HOSTKEY $($f[0]) $($f[1])" })
    # ssh usa el primer valor de cada opción: estas ganan a las que pasa el módulo.
    $sshOpts = @('-o', "UserKnownHostsFile=$($knownHosts -replace '\\', '/')", '-o', 'StrictHostKeyChecking=yes', '-o', 'UpdateHostKeys=no')
    $hello = & ssh @sshOpts -i $keyPath -p $SshHostPort -o BatchMode=yes deploy@127.0.0.1 'echo READY' 2>&1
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
        '  "scripts": { "build": "tsc -p tsconfig.json && git rev-parse --short HEAD > dist/COMMIT" },'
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
    # ssh y scp del módulo, con el known_hosts de la prueba (una función gana a un ejecutable), y
    # anotados en $remote para contar las conexiones (scp con sus argumentos: qué subió).
    $remote = New-Object System.Collections.Generic.List[string]
    $realSsh = (Get-Command ssh -CommandType Application | Select-Object -First 1).Source
    $realScp = (Get-Command scp -CommandType Application | Select-Object -First 1).Source
    & (Get-Module macss-devops) {
        param($sshExe, $scpExe, $opts, $log)
        Set-Item -Path function:script:ssh -Value ({ $log.Add('ssh'); & $sshExe @opts @args }.GetNewClosure())
        Set-Item -Path function:script:scp -Value ({ $log.Add("scp $($args -join ' ')"); & $scpExe @opts @args }.GetNewClosure())
    } $realSsh $realScp $sshOpts $remote

    function Current { (Invoke-InContainer "basename `"`$(readlink /opt/app/$APP/current 2>/dev/null)`" 2>/dev/null || true") }

    Push-Location $project
    try {
        # ── A. El plan ──────────────────────────────────────────────────────
        Write-Host "==> A. -Plan" -ForegroundColor Cyan
        $before = Get-TreeFingerprint $project
        $plan = (Publish-NodeApi -Plan 6>&1 | Out-String)
        Check ($plan -match "Origen:\s+commit $sha \(HEAD\), se arma en WSL \(") 'el plan dice el commit y que se arma en WSL'
        Check ($plan -match 'no en /mnt/c') 'y que no es en /mnt/c'
        Check ($plan -match "Copiar el commit $sha como un clon superficial de git del repositorio entero \(solo ese commit, con su \.git.*\) a WSL \(.*la carpeta del proyecto no se toca") 'el primer paso copia el commit, como un clon con su .git'
        Check ($plan -match 'npm ci \(con devDependencies\) \+ npm run build, y npm ci --omit=dev') 'los pasos de npm'
        Check ($plan -match 'Verificar que exista dist/main\.js; empaquetar dist/') 'el chequeo antes de subir'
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
        Write-Host ($deploy -split "`n" | Where-Object { $_ -match 'Build dir|Origen|Artefacto|responde' } | Out-String) -ForegroundColor DarkGray
        Check ($deploy -match 'Build dir: /tmp/') 'compiló en /tmp de WSL'
        Check ($deploy -match 'Node:\s+v22\.\d+\.\d+ en WSL \([^)]+\) \(build\), v22\.\d+\.\d+ en el servidor') 'el resumen del apply muestra los dos node'
        Check ($deploy -match 'Node v22\.\d+\.\d+ \(build\)') 'el build usó el Node 22 de WSL'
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
        Check ((Invoke-InContainer "cat /opt/app/$APP/releases/$r1/dist/COMMIT") -eq $sha) 'el build llamó a git en el clon de HEAD: git rev-parse da el commit del proyecto (#221)'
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

        # ── E. Sin node para el usuario deploy ──────────────────────────────
        Write-Host "==> E. El servidor no tiene node en el PATH del usuario" -ForegroundColor Cyan
        Invoke-InContainer "echo 'export PATH=/usr/bin:/bin' > /home/deploy/.nvm/nvm.sh" | Out-Null
        $planE = (Publish-NodeApi -Plan 6>&1 | Out-String)
        Check ($planE -match 'Node:\s+v22\.\d+\.\d+ en WSL \([^)]+\) \(build\), desconocido en el servidor') 'el plan muestra la versión del servidor como desconocida'
        Check ($planE -match 'BLOQUEANTE: No se pudo determinar la versión de Node\.js en el servidor contenedor para el usuario deploy') 'y bloquea'
        $err = $null
        try { Publish-NodeApi -Apply -AutoApprove 6>$null | Out-Null } catch { $err = $_.Exception.Message }
        Check ($err -match 'No se pudo determinar la versión de Node') "-Apply se niega ($err)"
        Check ((Current) -eq "$r1-dirty") 'current no se movió'
        Invoke-InContainer 'rm -rf /home/deploy/.nvm /home/deploy/.fakenode' | Out-Null
    } finally {
        Pop-Location
    }

    # ── pnpm (ADR 0034): un workspace con la API en apps/api ────────────────
    Write-Host "==> Workspace pnpm: registro local, fixture y lockfile" -ForegroundColor Cyan
    $distro = & (Get-Module macss-devops) { (Get-NodeApiBuildEnvironment).Distro }
    function ConvertTo-WslTestPath([string]$p) { & (Get-Module macss-devops) { param($x, $d) ConvertTo-WSLPath -winPath $x -WSLDistro $d } $p $distro }
    # Los fixtures en LF: un parche con CRLF no aplica, y el lockfile guarda el hash del parche.
    function Write-Lf([string]$Path, [string[]]$Lines) {
        New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force | Out-Null
        [IO.File]::WriteAllText($Path, (($Lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding $false))
    }

    # El addon N-API, como paquete con scope de un registro local (el mismo C que el de npm).
    $wsAddon = Join-Path $workDir 'wsstage/package'
    New-Item -ItemType Directory -Path (Split-Path $wsAddon -Parent) -Force | Out-Null
    Copy-Item -Path $addon -Destination (Split-Path $wsAddon -Parent) -Recurse
    Write-Lf (Join-Path $wsAddon 'package.json') '{"name":"@fixture/native-hello","version":"1.0.0","main":"index.js","gypfile":true,"scripts":{"install":"node-gyp rebuild"}}'
    # Un tarball reproducible (fecha, dueño, permisos y orden fijos; gzip sin nombre ni fecha): pnpm
    # guarda en el home de WSL la metadata del registro, y un tarball distinto en cada corrida no
    # coincidiría con su integridad.
    $addonTgz = Join-Path $workDir 'fixture-native-hello-1.0.0.tgz'
    Write-Lf (Join-Path $workDir 'pack.sh') @(
        'set -euo pipefail'
        'cd "$1" && tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner --mode=u=rwX,go=rX -cf - package | gzip -n > "$2"'
    )
    & wsl.exe -d $distro -- bash (ConvertTo-WslTestPath (Join-Path $workDir 'pack.sh')) (ConvertTo-WslTestPath (Split-Path $wsAddon -Parent)) (ConvertTo-WslTestPath $addonTgz)
    if (-not (Test-Path -LiteralPath $addonTgz)) { throw 'No se armó el tarball del addon.' }
    Write-Lf (Join-Path $workDir 'registry.js') @(
        '// Registro npm mínimo para un paquete: GET /<nombre> (packument) y GET /-/<archivo>.tgz.'
        'const http = require("http"), fs = require("fs"), path = require("path"), crypto = require("crypto");'
        'const [tgz, port, pidFile] = [process.argv[2], Number(process.argv[3]), process.argv[4]];'
        'const data = fs.readFileSync(tgz);'
        'const pkg = JSON.parse(require("child_process").execFileSync("tar", ["-xOzf", tgz, "package/package.json"]));'
        'const file = path.basename(tgz);'
        'const integrity = "sha512-" + crypto.createHash("sha512").update(data).digest("base64");'
        'const shasum = crypto.createHash("sha1").update(data).digest("hex");'
        'http.createServer((req, res) => {'
        '  const url = decodeURIComponent(req.url);'
        '  if (url === "/" + pkg.name) {'
        '    res.writeHead(200, { "content-type": "application/json" });'
        '    res.end(JSON.stringify({ name: pkg.name, "dist-tags": { latest: pkg.version }, versions: { [pkg.version]:'
        '      { ...pkg, dist: { tarball: `http://${req.headers.host}/-/${file}`, integrity, shasum } } } }));'
        '  } else if (url === "/-/" + file) { res.writeHead(200); res.end(data); }'
        '  else { res.writeHead(404); res.end(); }'
        '}).listen(port, "127.0.0.1", () => fs.writeFileSync(pidFile, String(process.pid)));'
    )
    $registry = Start-Process -FilePath 'wsl.exe' -PassThru -WindowStyle Hidden -ArgumentList @(
        '-d', $distro, '--', 'node', (ConvertTo-WslTestPath (Join-Path $workDir 'registry.js')),
        (ConvertTo-WslTestPath $addonTgz), "$REGISTRY_PORT", (ConvertTo-WslTestPath $registryPidFile))
    for ($i = 0; $i -lt 30 -and -not (Test-Path -LiteralPath $registryPidFile); $i++) { Start-Sleep -Seconds 1 }
    if (-not (Test-Path -LiteralPath $registryPidFile)) { throw 'El registro local no arrancó en WSL.' }

    $ws = Join-Path $workDir 'ws'
    $wsApi = Join-Path $ws 'apps/api'
    Write-Lf (Join-Path $ws 'package.json') "{`"name`":`"ws-root`",`"private`":true,`"packageManager`":`"pnpm@$PNPM`"}"
    Write-Lf (Join-Path $ws '.npmrc') "@fixture:registry=http://127.0.0.1:$REGISTRY_PORT/"
    Write-Lf (Join-Path $ws 'pnpm-workspace.yaml') @(
        'packages:'
        '  - apps/*'
        '  - packages/*'
        'injectWorkspacePackages: true'
        'onlyBuiltDependencies:'
        '  - "@fixture/native-hello"'
        'patchedDependencies:'
        '  is-number@7.0.0: patches/is-number@7.0.0.patch'
    )
    Write-Lf (Join-Path $ws 'patches/is-number@7.0.0.patch') @(
        'diff --git a/index.js b/index.js'
        '--- a/index.js'
        '+++ b/index.js'
        '@@ -16,3 +16,4 @@ module.exports = function(num) {'
        '   }'
        '   return false;'
        ' };'
        '+module.exports.patched = "patched-ok";'
    )
    Write-Lf (Join-Path $ws '.gitignore') 'node_modules/'
    Write-Lf (Join-Path $ws 'packages/greet/package.json') '{"name":"@ws/greet","version":"1.0.0","main":"index.js"}'
    Write-Lf (Join-Path $ws 'packages/greet/index.js') 'module.exports = (n) => "hello " + n;'
    Write-Lf (Join-Path $wsApi 'package.json') @(
        '{'
        "  `"name`": `"$WSAPP`", `"version`": `"3.0.0`","
        '  "scripts": { "build": "node build.js" },'
        '  "dependencies": { "@ws/greet": "workspace:*", "is-number": "7.0.0", "@fixture/native-hello": "1.0.0" },'
        '  "devDependencies": { "left-pad": "1.3.0" }'
        '}'
    )
    # build:true pide un tsconfig.json; el build de este fixture es build.js y no lo usa.
    Write-Lf (Join-Path $wsApi 'tsconfig.json') '{ "compilerOptions": { "outDir": "dist" } }'
    Write-Lf (Join-Path $wsApi 'build.js') @(
        'require("left-pad");'
        'const fs = require("fs");'
        'fs.mkdirSync("dist", { recursive: true });'
        'fs.copyFileSync("src/main.js", "dist/main.js");'
    )
    Write-Lf (Join-Path $wsApi 'src/main.js') @(
        'const http = require("http"), fs = require("fs"), path = require("path");'
        'const greet = require("@ws/greet"), isNumber = require("is-number"), native = require("@fixture/native-hello");'
        'const env = {};'
        'try { for (const l of fs.readFileSync(".env", "utf8").split(/\r?\n/)) { const m = l.match(/^\s*([A-Za-z_]\w*)\s*=\s*(.*)$/); if (m) env[m[1]] = m[2]; } } catch (e) {}'
        'const port = process.env.PORT || env.PORT || 8080;'
        'let release;'
        'try { release = (fs.readFileSync(path.join(__dirname, "..", "RELEASE"), "utf8").match(/^release=(.*)$/m) || [])[1]; } catch (e) {}'
        'http.createServer((req, res) => {'
        '  if (req.url === "/health") {'
        '    res.writeHead(200, { "content-type": "application/json" });'
        '    res.end(JSON.stringify({ status: "ok", release, greet: greet("deploy"), patched: isNumber.patched, native: native.hello(), platform: process.platform }));'
        '    return;'
        '  }'
        '  res.writeHead(404); res.end();'
        '}).listen(port);'
    )
    Write-Lf (Join-Path $wsApi 'publish.yaml') @(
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
    # La API ignora su dist en su propio .gitignore: pnpm deploy no lo copiaría.
    Write-Lf (Join-Path $wsApi '.gitignore') @('.env', '.env.*', 'node_modules/', 'dist/', 'generated.txt')
    Write-Lf (Join-Path $wsApi '.env') @('MACSS_DEPLOY_SSH_ALIAS=contenedor', "PORT=$WSPORT")

    # El lockfile lo escribe un pnpm de la prueba, en una copia en Linux, con su propio store y su
    # propia caché (la metadata de una corrida anterior daría otra integridad); solo vuelve
    # pnpm-lock.yaml.
    Write-Lf (Join-Path $workDir 'lock.sh') @(
        'set -euo pipefail'
        'T=$(mktemp -d); trap ''rm -rf "$T"'' EXIT'
        'cp -r "$1/." "$T/ws"'
        "npm install --prefix `"`$T/hp`" --no-audit --no-fund pnpm@$PNPM >/dev/null"
        '(cd "$T/ws" && "$T/hp/node_modules/.bin/pnpm" install --lockfile-only --store-dir "$T/store" --config.cache-dir="$T/cache")'
        'cp "$T/ws/pnpm-lock.yaml" "$1/pnpm-lock.yaml"'
    )
    $lockOut = & wsl.exe -d $distro -- bash (ConvertTo-WslTestPath (Join-Path $workDir 'lock.sh')) (ConvertTo-WslTestPath $ws) 2>&1
    if (-not (Test-Path (Join-Path $ws 'pnpm-lock.yaml'))) { throw "No se generó pnpm-lock.yaml: $($lockOut -join "`n")" }
    git -C $ws init -q
    git -C $ws config core.autocrlf false
    git -C $ws add -A
    git -C $ws -c user.email=t@example.test -c user.name=t commit -q -m ws
    $wsSha = (git -C $ws rev-parse --short HEAD).Trim()
    $w1 = "v3.0.0+$wsSha"

    # Lo que tiene el desarrollador: node_modules de Windows en la raíz y en la API, un dist viejo y
    # un archivo generado. Nada versionado.
    $wsLocalNode = Join-Path $wsApi 'node_modules/@fixture/native-hello/build/Release/hello.node'
    New-Item -ItemType Directory -Path (Split-Path $wsLocalNode -Parent), (Join-Path $ws 'node_modules/.pnpm'), (Join-Path $wsApi 'dist') -Force | Out-Null
    [IO.File]::WriteAllBytes($wsLocalNode, [byte[]](0x4d, 0x5a, 0x90, 0) + [byte[]](1..60))
    Set-Content (Join-Path $ws 'node_modules/.modules.yaml') 'local'
    Set-Content (Join-Path $wsApi 'dist/main.js') 'STALE local build'
    Set-Content (Join-Path $wsApi 'generated.txt') 'generated locally'

    function WsCurrent { (Invoke-InContainer "basename `"`$(readlink /opt/app/$WSAPP/current 2>/dev/null)`" 2>/dev/null || true") }
    function WsReleases { (@(Invoke-InContainer "ls /opt/app/$WSAPP/releases 2>/dev/null || true") -join ',') }

    Push-Location $wsApi
    try {
        # ── F. El plan con pnpm ─────────────────────────────────────────────
        Write-Host "==> F. -Plan con pnpm" -ForegroundColor Cyan
        $wsBefore = Get-TreeFingerprint $ws
        $planF = (Publish-NodeApi -Plan 6>&1 | Out-String)
        Write-Host ($planF -split "`n" | Where-Object { $_ -match 'Origen|pnpm' } | Out-String) -ForegroundColor DarkGray
        Check ($planF -match "Origen:\s+commit $wsSha \(HEAD\), el repositorio entero con el componente en apps/api, se arma en WSL \(") 'el plan dice el commit, el repositorio entero y el componente'
        Check ($planF -match "pnpm $([regex]::Escape($PNPM)) \(packageManager de package\.json\)") 'la versión de pnpm y el archivo que la declara'
        Check ($planF -match "npm install --prefix <tmp>/pm pnpm@$([regex]::Escape($PNPM))") 'cómo se instala pnpm'
        Check ($planF -match 'pnpm install --frozen-lockfile \+ pnpm run build, y pnpm --filter \. deploy --prod --config\.force-legacy-deploy=false <tmp>/prod') 'los comandos de pnpm'
        Check ($planF -notmatch 'BLOQUEANTE') 'sin bloqueantes'
        Check ((@(Get-TreeFingerprint $ws) -join "`n") -eq ($wsBefore -join "`n")) 'el plan no tocó el repositorio'

        # ── G. El despliegue con pnpm, con el .node local abierto ───────────
        Write-Host "==> G. -Apply con pnpm" -ForegroundColor Cyan
        $lock = [IO.File]::Open($wsLocalNode, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        $remote.Clear()
        try { $deployG = (& { try { Publish-NodeApi -Apply -AutoApprove 6>&1 } catch { "EXCEPCION: $($_.Exception.Message)" } } | Out-String) }
        finally { $lock.Dispose(); $lock = $null }
        $err = if ($deployG -match 'EXCEPCION: (.+)') { $Matches[1] } else { $null }
        if ($err) { Write-Host $deployG -ForegroundColor Red }
        Check (-not $err) 'el despliegue terminó sin error'
        Check ($deployG -match "(?m)^\s*pnpm $([regex]::Escape($PNPM)) \(build\)\s*$") "el log muestra pnpm -v = $PNPM"
        Check ($deployG -match 'Build dir: /tmp/') 'compiló en /tmp de WSL'
        Check ((WsCurrent) -eq $w1) "current -> $w1"
        Check (@($remote | Where-Object { $_ -match '^scp .*\.tar\.gz' }).Count -eq 1) 'subió el artefacto por scp (el control de H)'
        $healthG = Invoke-InContainer "curl -s http://127.0.0.1:$WSPORT/health"
        Write-Host "    $healthG" -ForegroundColor DarkGray
        Check ($healthG -match [regex]::Escape("`"release`":`"$w1`"")) 'el healthcheck responde el release'
        Check ($healthG -match '"greet":"hello deploy"') 'con el paquete interno (workspace:*)'
        Check ($healthG -match '"patched":"patched-ok"') 'con el código parcheado'
        Check ($healthG -match '"native":"native-ok"' -and $healthG -match '"platform":"linux"') 'y el addon nativo cargó en Linux'
        $relG = "/opt/app/$WSAPP/releases/$w1"
        $magicG = Invoke-InContainer "head -c 4 `$(readlink -f $relG/node_modules/@fixture/native-hello)/build/Release/hello.node | od -An -tx1 | tr -d ' \n'"
        Check ($magicG -eq '7f454c46') "el .node del release es ELF ($magicG)"
        $escaping = Invoke-InContainer "cd $relG && find . -type l | while read -r l; do t=`$(realpath -m `"`$l`"); case `"`$t`" in $relG/*) ;; *) echo `"`$l -> `$(readlink `"`$l`")`";; esac; done"
        Check (-not $escaping) "ningún symlink sale del release ($escaping)"
        $filesG = Invoke-InContainer "cd $relG && ls -A"
        Check (($filesG -contains 'dist') -and ($filesG -contains 'node_modules') -and ($filesG -contains 'package.json')) 'el release lleva dist (aunque su .gitignore lo liste), node_modules y package.json'
        Check (-not ($filesG -contains 'src') -and -not ($filesG -contains 'pnpm-workspace.yaml')) 'y no el fuente ni la raíz del workspace'
        Check ((Invoke-InContainer "test -e $relG/node_modules/left-pad && echo si || echo no") -eq 'no') 'sin devDependencies'
        Check ((Invoke-InContainer "grep -c STALE $relG/dist/main.js || true") -eq '0') 'el dist del release es el compilado, no el local'
        Check (((Get-TreeFingerprint $ws) -join "`n") -eq ($wsBefore -join "`n")) 'el repositorio quedó idéntico (node_modules, dist, generados)'
        Check ([IO.File]::ReadAllBytes($wsLocalNode)[0] -eq 0x4d) 'el .node local sigue siendo el de Windows'

        # ── H. Lockfile desactualizado: falla en el build, sin subir nada ───
        Write-Host "==> H. Lockfile desactualizado" -ForegroundColor Cyan
        (Get-Content (Join-Path $wsApi 'package.json') -Raw) -replace '"is-number": "7.0.0"', '"is-number": "7.0.0", "is-odd": "3.0.1"' |
            ForEach-Object { [IO.File]::WriteAllText((Join-Path $wsApi 'package.json'), $_) }
        git -C $ws -c user.email=t@example.test -c user.name=t commit -q -am 'sin lockfile'
        $releasesH = WsReleases
        $remote.Clear()
        $applyH = (& { try { Publish-NodeApi -Apply -AutoApprove 6>&1 } catch { "EXCEPCION: $($_.Exception.Message)" } } | Out-String)
        Check ($applyH -match 'EXCEPCION: El armado del artefacto') '-Apply falla en el armado'
        Check ($applyH -match 'ERR_PNPM_OUTDATED_LOCKFILE') 'y muestra el mensaje de pnpm'
        $wH = "v3.0.0+$((git -C $ws rev-parse --short HEAD).Trim())"
        Check (-not ($remote | Where-Object { $_ -match '^scp .*\.tar\.gz' })) 'sin subir el artefacto (scp solo del probe de Node, antes del build)'
        Check ((Invoke-InContainer "test -e '/tmp/$WSAPP-$wH.tar.gz' && echo si || echo no") -eq 'no') 'el tarball no está en el servidor'
        Check ((WsReleases) -eq $releasesH) 'sin release nuevo'
        Check ((WsCurrent) -eq $w1) 'current no se movió'
        git -C $ws reset -q --hard HEAD~1

        # ── I. Cambio sin commitear fuera del componente ────────────────────
        Write-Host "==> I. Cambio sin commitear en packages/greet" -ForegroundColor Cyan
        Write-Lf (Join-Path $ws 'packages/greet/index.js') 'module.exports = (n) => "CHANGED " + n;'
        $remote.Clear()
        $err = $null
        try { Publish-NodeApi -Apply -AutoApprove 6>$null | Out-Null } catch { $err = $_.Exception.Message }
        Check ($err -match 'cambios sin commitear' -and $err -match '-AllowDirty') "sin -AllowDirty se niega ($err)"
        Check ($remote.Count -eq 0) "sin conectarse ($($remote.Count) conexiones)"
        $planI = (Publish-NodeApi -Plan 6>&1 | Out-String)
        Check ($planI -match 'AVISO:\s+el repositorio tiene cambios sin commitear') 'el plan avisa que el repositorio tiene cambios'
        $err = $null
        try { Publish-NodeApi -Apply -AutoApprove -AllowDirty 6>$null 3>$null | Out-Null } catch { $err = $_.Exception.Message }
        Check (-not $err) "con -AllowDirty despliega ($err)"
        Check ((WsCurrent) -eq "$w1-dirty") "current -> $w1-dirty"
        Check ((Invoke-InContainer "curl -s http://127.0.0.1:$WSPORT/health") -match '"greet":"hello deploy"') 'el release es HEAD, sin el cambio'
        git -C $ws checkout -q -- packages/greet/index.js

        # ── J. Un packageManager que no se despliega ────────────────────────
        Write-Host "==> J. packageManager yarn" -ForegroundColor Cyan
        Write-Lf (Join-Path $ws 'package.json') '{"name":"ws-root","private":true,"packageManager":"yarn@4.1.0"}'
        git -C $ws -c user.email=t@example.test -c user.name=t commit -q -am yarn
        $remote.Clear()
        $planJ = (Publish-NodeApi -Plan 6>&1 | Out-String)
        Check ($planJ -match 'BLOQUEANTE: package\.json declara "packageManager": "yarn@4\.1\.0"') 'el plan bloquea nombrando el archivo y el campo'
        Check ($planJ -match '"packageManager": "pnpm@10\.34\.10"') 'con un ejemplo'
        $remote.Clear()
        $releasesJ = WsReleases
        $applyJ = (& { try { Publish-NodeApi -Apply -AutoApprove 6>&1 } catch { "EXCEPCION: $($_.Exception.Message)" } } | Out-String)
        Check ($applyJ -match 'EXCEPCION: Publish-NodeApi no despliega: package\.json declara "packageManager": "yarn@4\.1\.0"') '-Apply se niega'
        Check ($applyJ -notmatch 'Build dir|Armando el artefacto') 'sin armar'
        Check ($remote.Count -eq 0) "sin conectarse ni subir ($($remote.Count) conexiones)"
        Check ((WsReleases) -eq $releasesJ) 'sin release nuevo'
    } finally {
        Pop-Location
    }
}
finally {
    if ($lock) { $lock.Dispose() }
    Write-Host "==> Limpieza..." -ForegroundColor DarkGray
    $env:USERPROFILE = $userProfilePrevio
    docker rm -f $CONTAINER 2>$null | Out-Null
    # El registro local: su proceso en WSL, por el PID que escribió, y el wsl.exe que lo lanzó.
    if ($distro -and (Test-Path -LiteralPath $registryPidFile)) {
        $registryPid = (Get-Content -LiteralPath $registryPidFile -Raw).Trim()
        if ($registryPid -match '^\d+$') { & wsl.exe -d $distro -- kill $registryPid 2>$null | Out-Null }
    }
    if ($registry -and -not $registry.HasExited) { Stop-Process -Id $registry.Id -Force -ErrorAction SilentlyContinue }
    if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue }
}

if ($script:failures -gt 0) {
    Write-Host "FALLARON $script:failures ASERCIONES" -ForegroundColor Red
    exit 1
}
Write-Host 'ALL NODEAPI BUILD CONTAINER TESTS PASSED' -ForegroundColor Green
