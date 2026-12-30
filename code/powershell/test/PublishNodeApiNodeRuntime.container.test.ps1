<#
.SYNOPSIS
Publish-NodeApi de punta a punta: el Node con que corre la app después de arrancar, y no solo el
que encuentra el plan (ADR 0031, decisión 7).

.DESCRIPTION
El plan compara el major de Node del build con el node que encuentra el sondeo del servidor (nvm,
luego el PATH). pm2 puede arrancar la app con otro: 'interpreter' en el ecosystem (modo fork), o
el node del daemon (modo cluster: los workers corren con él). Después de arrancar, el despliegue y
-RollbackTo leen el Node de los procesos vivos y lo comparan con el major del build, que queda en
el RELEASE (node_major=).

Servidor: node:22 en el PATH, más un Node 20 de verdad en /opt/node20/bin/node (copiado de la
imagen node:20). Proyecto build:true con dos addons compilados por npm ci en WSL (Node 22): uno
N-API, que carga con cualquier major, y uno de la API de V8 (NODE_MODULE), atado al ABI. /health
devuelve process.version y el resultado de cada addon.

  S0. fork, sin interpreter: -Apply en verde; los procesos corren con Node 22; RELEASE registra
      node_major=22. El build corre `bash scripts/build.sh` en un repo con core.autocrlf=true
      (issue de CRLF de git archive), y el paquete trae binarios precompilados con la plataforma
      en el nombre del archivo, como oracledb (win32 y darwin junto al de Linux).
  S1. ecosystem con interpreter: /opt/node20/bin/node: -Apply falla después de arrancar, con el
      proceso, las dos versiones y cómo volver; /health confirma Node 20 y el addon de V8 roto.
  R1. -RollbackTo previous -Apply vuelve a S0, verificado con Node 22.
  R2. -RollbackTo <release de S1> -Apply: la verificación falla por el Node y se vuelve sola a S0.
  S2. modo cluster con el daemon de pm2 arrancado con Node 20: -Apply falla y apunta al daemon.
  S3. S1 con runtime.allowNodeMajorMismatch: true: -Apply termina con un aviso.

En Windows el build corre en WSL, como en un despliegue real. Opt-in, como los demás
*.container.test.*: no lo recoge la corrida Pester de CI.

.NOTES
Requiere: docker, ssh, scp, ssh-keygen, git, npm y tar en Windows, y WSL con node 22, npm,
python3, make y un compilador de C++ (node-gyp).
Usa el puerto host 22190 y los contenedores d189-noderuntime y d189-node20src (temporal).

Agrega la host key del contenedor a ~/.ssh/known_hosts y, al final, restaura el archivo byte a
byte (no con ssh-keygen -R, que lo reescribe: issue #186).
#>
[CmdletBinding()]
param([int]$SshHostPort = 22190)

$ErrorActionPreference = 'Stop'
$CONTAINER = 'd189-noderuntime'
$SRC20 = 'd189-node20src'
$IMG = 'node:22-bookworm-slim'
$APP = 'demo'
$PORT = 3190
$HOSTKEY = "[127.0.0.1]:$SshHostPort"
$workDir = Join-Path ([IO.Path]::GetTempPath()) "d189-noderuntime-$([guid]::NewGuid().ToString('N').Substring(0,8))"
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

function New-Addon([string]$Name, [string]$File, [string[]]$Source) {
    $stage = Join-Path $workDir "stage-$Name"
    $pkg = Join-Path $stage 'package'
    New-Item -ItemType Directory -Path $pkg -Force | Out-Null
    Set-Content (Join-Path $pkg 'package.json') "{`"name`":`"$Name`",`"version`":`"1.0.0`",`"main`":`"index.js`",`"gypfile`":true,`"scripts`":{`"install`":`"node-gyp rebuild`"}}"
    Set-Content (Join-Path $pkg 'binding.gyp') "{ `"targets`": [ { `"target_name`": `"hello`", `"sources`": [ `"$File`" ] } ] }"
    Set-Content (Join-Path $pkg 'index.js') 'module.exports = require("./build/Release/hello.node");'
    Set-Content (Join-Path $pkg $File) $Source
    Push-Location $stage; try { & tar -czf "$Name-1.0.0.tgz" package } finally { Pop-Location }
    Move-Item (Join-Path $stage "$Name-1.0.0.tgz") (Join-Path $project 'vendor')
}

# Un paquete con binarios precompilados para cada plataforma en la misma carpeta, con la plataforma
# en el nombre del archivo (la estructura de oracledb 6.10.0). La app no lo carga: el contenido son
# cabeceras de cada formato.
function New-PrebuiltPackage {
    $stage = Join-Path $workDir 'stage-prebuilt'
    $rel = Join-Path $stage 'package/build/Release'
    New-Item -ItemType Directory -Path $rel -Force | Out-Null
    Set-Content (Join-Path $stage 'package/package.json') '{"name":"multi-prebuilt","version":"6.10.0","main":"index.js"}'
    Set-Content (Join-Path $stage 'package/index.js') 'module.exports = "not loaded";'
    $elf = [byte[]](0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0) + [byte[]](1..24)
    $pe = [byte[]](0x4d, 0x5a, 0x90, 0) + [byte[]](1..28)
    $macho = [byte[]](0xcf, 0xfa, 0xed, 0xfe) + [byte[]](1..28)
    [IO.File]::WriteAllBytes((Join-Path $rel 'multi-6.10.0-linux-x64.node'), $elf)
    [IO.File]::WriteAllBytes((Join-Path $rel 'multi-6.10.0-win32-x64.node'), $pe)
    [IO.File]::WriteAllBytes((Join-Path $rel 'multi-6.10.0-darwin-arm64.node'), $macho)
    Push-Location $stage; try { & tar -czf 'multi-prebuilt-6.10.0.tgz' package } finally { Pop-Location }
    Move-Item (Join-Path $stage 'multi-prebuilt-6.10.0.tgz') (Join-Path $project 'vendor')
}

function Set-Ecosystem([string]$Extra, [switch]$AllowMismatch) {
    Set-Content (Join-Path $project 'ecosystem.config.js') "module.exports = { apps: [{ name: '$APP', script: 'dist/server.js', cwd: '/opt/app/$APP/current', $Extra env: { PORT: '$PORT' } }] };"
    $yaml = @('runtime:', '  processManager: pm2', '  build: true', '  entrypoint: dist/server.js')
    if ($AllowMismatch) { $yaml += '  allowNodeMajorMismatch: true' }
    Set-Content (Join-Path $project 'publish.yaml') ($yaml + @('health:', '  retries: 5', '  interval: 1'))
    & git -C $project add -A 2>$null
    & git -C $project -c user.email=t@t -c user.name=t commit -q -m "ecosystem: $Extra $AllowMismatch"
    return "v1.0.0+$("$(& git -C $project rev-parse --short HEAD)".Trim())"
}

function Invoke-Cmdlet([scriptblock]$Call) {
    $err = $null
    $out = (& { try { & $Call 6>&1 3>&1 } catch { $script:lastErr = $_.Exception.Message } } | Out-String)
    $err = $script:lastErr; $script:lastErr = $null
    return [pscustomobject]@{ Out = $out; Error = $err }
}

function Get-Health { "$(Invoke-InContainer "curl -s --max-time 3 http://127.0.0.1:$PORT/health || echo SIN_RESPUESTA")" }
function Get-Current { "$(Invoke-InContainer "basename `$(readlink -f /opt/app/$APP/current)")".Trim() }
function Restart-Pm2Daemon([string]$PathPrefix) {
    Invoke-InContainer "pm2 kill >/dev/null 2>&1; PATH=$PathPrefix`$PATH pm2 ping >/dev/null 2>&1; true" -AsDeploy | Out-Null
}

foreach ($tool in 'docker', 'ssh', 'scp', 'ssh-keygen', 'git', 'npm', 'wsl', 'tar') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Falta '$tool' en el PATH." }
}

$knownHosts = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.ssh/known_hosts'
$knownHostsBytes = if (Test-Path -LiteralPath $knownHosts) { [IO.File]::ReadAllBytes($knownHosts) } else { $null }

try {
    New-Item -ItemType Directory -Path $workDir, (Join-Path $project 'vendor'), (Join-Path $project 'scripts') -Force | Out-Null

    # ── Servidor: node 22 en el PATH, un Node 20 aparte, pm2, despliegue sin sudo ──
    docker rm -f $CONTAINER $SRC20 2>$null | Out-Null
    Write-Host "==> Arrancando servidor ($IMG) en 127.0.0.1:$SshHostPort, con un Node 20 en /opt/node20..." -ForegroundColor Cyan
    docker create --name $SRC20 node:20-bookworm-slim | Out-Null
    docker cp "${SRC20}:/usr/local/bin/node" (Join-Path $workDir 'node20') | Out-Null
    docker rm -f $SRC20 | Out-Null
    docker run -d --name $CONTAINER -p "${SshHostPort}:22" $IMG sleep infinity | Out-Null
    Invoke-InContainer 'apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server curl procps >/dev/null && npm install -g pm2 >/dev/null 2>&1' | Out-Null
    Invoke-InContainer @"
mkdir -p /run/sshd /opt/node20/bin
useradd -m -s /bin/bash deploy
mkdir -p /home/deploy/.ssh && chmod 700 /home/deploy/.ssh
install -d -o deploy -g deploy -m 755 /opt/app /opt/app/$APP
"@ | Out-Null
    docker cp (Join-Path $workDir 'node20') "${CONTAINER}:/opt/node20/bin/node" | Out-Null
    $node20 = "$(Invoke-InContainer 'chmod 755 /opt/node20/bin/node && /opt/node20/bin/node -v')".Trim()
    if ($node20 -notmatch '^v20\.') { throw "El Node 20 del contenedor no responde: $node20" }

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

    # ── Proyecto: build:true, dos addons y un paquete con prebuilds de varias plataformas ──
    New-Addon 'napi-hello' 'hello.c' @(
        '#include <node_api.h>'
        'static napi_value Hello(napi_env env, napi_callback_info info) { napi_value s; napi_create_string_utf8(env, "napi-ok", NAPI_AUTO_LENGTH, &s); return s; }'
        'NAPI_MODULE_INIT() { napi_value fn; napi_create_function(env, "hello", NAPI_AUTO_LENGTH, Hello, NULL, &fn); napi_set_named_property(env, exports, "hello", fn); return exports; }'
    )
    New-Addon 'v8-hello' 'hello.cc' @(
        '#include <node.h>'
        'void Method(const v8::FunctionCallbackInfo<v8::Value>& a) { a.GetReturnValue().Set(v8::String::NewFromUtf8(a.GetIsolate(), "v8-ok").ToLocalChecked()); }'
        'void Init(v8::Local<v8::Object> exports) { NODE_SET_METHOD(exports, "hello", Method); }'
        'NODE_MODULE(NODE_GYP_MODULE_NAME, Init)'
    )
    New-PrebuiltPackage
    Set-Content (Join-Path $project 'server.js') @(
        'const http = require("http");'
        'function tryLoad(n) { try { return require(n).hello(); } catch (e) { return "ERR " + String(e.message).split("\n")[0].slice(0, 120); } }'
        'const napi = tryLoad("napi-hello"), v8 = tryLoad("v8-hello");'
        'http.createServer((q, s) => { s.writeHead(200, {"content-type":"application/json"}); s.end(JSON.stringify({ status: "ok", node: process.version, napi, v8 })); }).listen(process.env.PORT || 8080);'
    )
    # El build es un script de shell: con core.autocrlf=true, git archive lo entregaba con CRLF y
    # bash fallaba en `set -euo pipefail`.
    [IO.File]::WriteAllText((Join-Path $project 'scripts/build.sh'), "#!/usr/bin/env bash`nset -euo pipefail`nmkdir -p dist`ncp server.js dist/server.js`n")
    Set-Content (Join-Path $project 'tsconfig.json') '{}'
    Set-Content (Join-Path $project 'package.json') ("{`"name`":`"$APP`",`"version`":`"1.0.0`",`"scripts`":{`"build`":`"bash scripts/build.sh`"}," +
        "`"dependencies`":{`"napi-hello`":`"file:vendor/napi-hello-1.0.0.tgz`",`"v8-hello`":`"file:vendor/v8-hello-1.0.0.tgz`",`"multi-prebuilt`":`"file:vendor/multi-prebuilt-6.10.0.tgz`"}}")
    Push-Location $project; try { & npm install --package-lock-only --ignore-scripts --no-audit --no-fund 2>&1 | Out-Null } finally { Pop-Location }
    Set-Content (Join-Path $project '.gitignore') @('.env', 'node_modules/', 'dist/')
    Set-Content (Join-Path $project '.env') @('MACSS_DEPLOY_SSH_ALIAS=contenedor', "PORT=$PORT")
    & git -C $project init -q
    & git -C $project config core.autocrlf true

    $homeFalso = Join-Path $workDir 'home'
    New-Item -ItemType Directory -Path (Join-Path $homeFalso '.ssh') -Force | Out-Null
    Set-Content (Join-Path $homeFalso '.ssh/config') @('Host contenedor', '    HostName 127.0.0.1', '    User deploy', "    Port $SshHostPort", "    IdentityFile $keyPath")
    $env:USERPROFILE = $homeFalso
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force

    Push-Location $project
    try {
        # ── S0 ──────────────────────────────────────────────────────────────
        Write-Host "==> S0. fork, sin interpreter" -ForegroundColor Cyan
        $r0 = Set-Ecosystem ''
        $res = Invoke-Cmdlet { Publish-NodeApi -Apply -AutoApprove }
        Check (-not $res.Error) "S0: -Apply en verde ($($res.Error))"
        Check ($res.Out -match 'Procesos con Node 22') 'S0: dice con qué Node corren los procesos'
        Check ($res.Out -match 'Native modules: [1-9]\d* ELF, 2 prebuilt for other platforms \(ignored\)') 'S0: los prebuilds con la plataforma en el nombre del archivo no bloquean (H1)'
        Check ((Get-Current) -eq $r0) "S0: current -> $r0"
        $rel = "$(Invoke-InContainer "cat /opt/app/$APP/releases/$r0/RELEASE")"
        Check ($rel -match 'node_major=22') 'S0: RELEASE registra node_major=22'
        Check ("$(Invoke-InContainer "test -f /opt/app/$APP/releases/$r0/dist/server.js && echo yes || echo no")" -match 'yes') 'S0: scripts/build.sh corrió desde un repo con core.autocrlf=true (H3)'
        $ls = "$(Invoke-InContainer "ls /opt/app/$APP/releases/$r0/node_modules/multi-prebuilt/build/Release")"
        Check ($ls -match 'linux-x64' -and $ls -match 'win32-x64' -and $ls -match 'darwin-arm64') 'S0: el paquete llega con sus binarios de todas las plataformas'
        $h = Get-Health
        Check ($h -match '"node":"v22\.' -and $h -match 'v8-ok' -and $h -match 'napi-ok') "S0: /health con Node 22 y los dos addons ($h)"

        # ── S1 ──────────────────────────────────────────────────────────────
        Write-Host "==> S1. interpreter: /opt/node20/bin/node" -ForegroundColor Cyan
        $r1 = Set-Ecosystem "interpreter: '/opt/node20/bin/node',"
        $res = Invoke-Cmdlet { Publish-NodeApi -Apply -AutoApprove }
        Check ([bool]$res.Error) 'S1: -Apply falla'
        Check ($res.Error -match "$APP \(pid \d+\) corre con Node v20\.") "S1: nombra el proceso y su Node ($($res.Error))"
        Check ($res.Error -match 'Node 22' -and $res.Error -match 'interpreter') 'S1: dice con qué se compiló y qué revisar'
        Check ($res.Error -match 'RollbackTo previous') 'S1: dice cómo volver'
        Check ($res.Out -notmatch 'Deploy completado') 'S1: no declara éxito'
        $h = Get-Health
        Check ($h -match '"node":"v20\.' -and $h -match '"v8":"ERR') "S1: el escenario es real: Node 20 y el addon de V8 no carga ($h)"

        # ── R1 ──────────────────────────────────────────────────────────────
        Write-Host "==> R1. -RollbackTo previous -Apply" -ForegroundColor Cyan
        $res = Invoke-Cmdlet { Publish-NodeApi -RollbackTo previous -Apply -AutoApprove }
        Check (-not $res.Error) "R1: el rollback a $r0 verifica ($($res.Error))"
        Check ((Get-Current) -eq $r0) "R1: current -> $r0"
        Check ((Get-Health) -match '"node":"v22\.') 'R1: /health con Node 22'

        # ── R2 ──────────────────────────────────────────────────────────────
        Write-Host "==> R2. -RollbackTo $r1 -Apply (el release del interpreter)" -ForegroundColor Cyan
        $res = Invoke-Cmdlet { Publish-NodeApi -RollbackTo $r1 -Apply -AutoApprove }
        Check ([bool]$res.Error) 'R2: el rollback falla'
        Check ($res.Error -match 'no verificó' -and $res.Error -match 'corre con Node v20\.') "R2: falla por el Node ($($res.Error))"
        Check ($res.Error -match "Se volvió a $([regex]::Escape($r0))") 'R2: vuelve solo al release de antes'
        Check ((Get-Current) -eq $r0) "R2: current -> $r0"
        Check ((Get-Health) -match '"node":"v22\.') 'R2: /health con Node 22 después de volver'

        # ── S2 ──────────────────────────────────────────────────────────────
        Write-Host "==> S2. cluster, con el daemon de pm2 arrancado con Node 20" -ForegroundColor Cyan
        Restart-Pm2Daemon '/opt/node20/bin:'
        $r2 = Set-Ecosystem "exec_mode: 'cluster', instances: 1,"
        $res = Invoke-Cmdlet { Publish-NodeApi -Apply -AutoApprove }
        Check ([bool]$res.Error) 'S2: -Apply falla'
        Check ($res.Error -match 'corre con Node v20\.' -and $res.Error -match 'daemon de pm2') "S2: apunta al node del daemon ($($res.Error))"
        Check ((Get-Health) -match '"node":"v20\.') 'S2: el escenario es real: los workers corren con Node 20'

        # ── S3 ──────────────────────────────────────────────────────────────
        Write-Host "==> S3. interpreter Node 20 con runtime.allowNodeMajorMismatch: true" -ForegroundColor Cyan
        Restart-Pm2Daemon ''
        $r3 = Set-Ecosystem "interpreter: '/opt/node20/bin/node'," -AllowMismatch
        $res = Invoke-Cmdlet { Publish-NodeApi -Apply -AutoApprove }
        Check (-not $res.Error) "S3: -Apply termina ($($res.Error))"
        Check ($res.Out -match 'AVISO: .*corre con Node v20\.') 'S3: avisa con qué Node corre'
        Check ((Get-Current) -eq $r3) "S3: current -> $r3"
    } finally { Pop-Location }
}
finally {
    $env:USERPROFILE = $userProfilePrevio
    docker rm -f $CONTAINER $SRC20 2>$null | Out-Null
    if ($null -ne $knownHostsBytes) { [IO.File]::WriteAllBytes($knownHosts, $knownHostsBytes) }
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue
}

if ($script:failures -gt 0) {
    Write-Host "FALLARON $($script:failures) COMPROBACIONES" -ForegroundColor Red
    exit 1
}
Write-Host "ALL NODE RUNTIME E2E TESTS PASSED" -ForegroundColor Green
