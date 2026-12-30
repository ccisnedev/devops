<#
.SYNOPSIS
Publish-NodeApi con un ecosystem de pm2 escrito a mano (#148): el cmdlet real contra un
contenedor con sshd, node y pm2, desplegando como un usuario sin sudo.

.DESCRIPTION
Sin cwd, pm2 registra el directorio físico del release y un restart o un rollback siguen
corriendo ese código (#110). Desde #148 el despliegue no procede si una app del ecosystem no
declara un cwd dentro de 'current':

  A. Un ecosystem.config.js con cwd en current despliega: pm_cwd = current, responde su release.
  B. Un segundo despliegue igual: current y el proceso pasan al release nuevo.
  C. Un rollback a un release cuyo ecosystem no declara cwd (como uno desplegado antes de esta
     regla): -Plan lo marca BLOQUEANTE y -Apply se niega antes de mover current; el proceso que
     corría sigue, con el mismo pid.
  G. Un rollback que no verifica, desde un release cuyo ecosystem no declara cwd: la vuelta
     automática arranca igual el release de origen (solo avisa) y queda sirviendo; no se niega.
  D. Un ecosystem.config.js sin cwd: -Plan dice que el servidor lo evalúa; -Apply sube el
     release, Install-NodeApi.sh se niega antes de mover current (exit 7) y el proceso que
     corría sigue corriendo, con el mismo pid, sin entrada en el historial.
  D2. El listado (-ShowReleases, el plan de un rollback) solo evalúa el ecosystem del destino.
  E. Un ecosystem.config.json con dos apps, una sin cwd: -Plan lo marca BLOQUEANTE y la nombra;
     -Apply se niega antes de subir nada.
  F. El mismo .json con cwd en las dos apps despliega, y las dos quedan con pm_cwd = current.
  H. Un .json con BOM, comentarios y comas finales (pm2 lo carga así): el plan y el servidor lo
     aceptan y despliega, y un rollback a ese release verifica.

El empaquetado (build:false) corre en WSL, como en un despliegue real desde Windows.
Opt-in: no lo recoge la corrida Pester de CI (igual que los *.container.test.*).

.NOTES
Requiere: docker, ssh, scp, ssh-keygen, git, npm y WSL con node/npm. -SshHostPort y
-ContainerName permiten correrlo junto a otras pruebas.
#>
[CmdletBinding()]
param(
    [int]$SshHostPort = 22148,
    [string]$ContainerName = 'macss-nodeapi-ecocwd-test'
)

$ErrorActionPreference = 'Stop'
$CONTAINER = $ContainerName
$IMG = 'node:22-bookworm-slim'
$APP = 'demo'
$PORT = 3148
$CURRENT = "/opt/app/$APP/current"
$HOSTKEY = "[127.0.0.1]:$SshHostPort"
$workDir = Join-Path ([IO.Path]::GetTempPath()) "nodeapi-eco-$([guid]::NewGuid().ToString('N').Substring(0,8))"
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
    # Lee su .env del directorio de trabajo (pm2 con ecosystem no lo carga): con cwd en current,
    # es el .env del release activo.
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
    Set-Content (Join-Path $project 'worker.js') 'setInterval(() => {}, 60000);'
    Set-Content (Join-Path $project 'lib/package.json') '{"name":"demo-lib","version":"1.0.0"}'
    Set-Content (Join-Path $project 'package.json') "{`"name`":`"$APP`",`"version`":`"1.0.0`",`"dependencies`":{`"demo-lib`":`"file:./lib`"}}"
    Push-Location $project
    try { & npm install --package-lock-only --silent 2>&1 | Out-Null } finally { Pop-Location }
    if (-not (Test-Path (Join-Path $project 'package-lock.json'))) { throw 'No se generó package-lock.json.' }
    Set-Content (Join-Path $project '.gitignore') @('.env', '.env.*', 'node_modules/', '.macss/')
    # Sin runtime.env ni runtime.processes: el módulo no genera el ecosystem, se usa el del repo.
    Set-Content (Join-Path $project 'publish.yaml') @(
        'runtime:'
        '  processManager: pm2'
        '  build: false'
        '  entrypoint: server.js'
        'health:'
        '  retries: 4'
        '  interval: 1'
        '  releaseField: release'
    )
    Set-Content (Join-Path $project '.env') @('MACSS_DEPLOY_SSH_ALIAS=contenedor', "PORT=$PORT")
    $ecoJs = Join-Path $project 'ecosystem.config.js'
    Set-Content $ecoJs "module.exports = { apps: [{ name: `"$APP`", script: `"server.js`", cwd: `"$CURRENT`" }] };"
    git -C $project init -q
    git -C $project add -A
    git -C $project -c user.email=t@example.test -c user.name=t commit -q -m init

    function Commit([string]$msg) {
        git -C $project add -A
        git -C $project -c user.email=t@example.test -c user.name=t commit -q -m $msg
        return "v1.0.0+$((git -C $project rev-parse --short HEAD).Trim())"
    }
    function Current { (Invoke-InContainer "basename `"`$(readlink $CURRENT)`"") }
    function Served { (Invoke-InContainer "curl -s http://127.0.0.1:$PORT/health") }
    function Get-ServerHistory { @(Invoke-InContainer "cat /opt/app/$APP/.macss/history") }
    function Get-Pid([string]$Name = $APP) { (Invoke-InContainer -AsDeploy "pm2 pid $Name") }
    function Get-PmCwd([string]$Name = $APP) {
        (Invoke-InContainer -AsDeploy "pm2 jlist | node -e 'for (const p of JSON.parse(require(`"fs`").readFileSync(0))) if (p.name === process.argv[1]) console.log(p.pm2_env.pm_cwd)' $Name")
    }
    function Get-LiveRelease([string]$Name = $APP) {
        (Invoke-InContainer -AsDeploy "pid=`$(pm2 pid $Name); basename `"`$(readlink -f /proc/`$pid/cwd)`"")
    }
    # Ejecuta y devuelve todo lo que dijo (host y error): el mensaje importa tanto como el resultado.
    function Invoke-Publish([hashtable]$Params) {
        $out = & {
            try { Publish-NodeApi @Params *>&1 } catch { "EXCEPCION: $($_.Exception.Message)" }
        }
        return (@($out) | ForEach-Object { "$_" }) -join "`n"
    }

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
        # ── A. .js con cwd en current ───────────────────────────────────────
        Write-Host "==> A. ecosystem.config.js con cwd en current" -ForegroundColor Cyan
        $r1 = "v1.0.0+$((git -C $project rev-parse --short HEAD).Trim())"
        $plan = Invoke-Publish @{ Plan = $true }
        Check ($plan -match 'Ecosystem:\s+ecosystem\.config\.js es código y no se ejecuta aquí') 'el plan dice que el .js lo evalúa el servidor'
        Check ($plan -notmatch 'EXCEPCION') 'el plan corre completo'
        $out = Invoke-Publish @{ Apply = $true; AutoApprove = $true }
        if ($out -match 'EXCEPCION') { Write-Host $out -ForegroundColor DarkGray }
        Check ($out -notmatch 'EXCEPCION') 'el despliegue termina bien'
        Check ((Current) -eq $r1) "current -> $r1"
        Check ((Get-PmCwd) -eq $CURRENT) 'pm2 registró el proceso con cwd = current'
        Check ((Served) -match [regex]::Escape("`"release`":`"$r1`"")) 'responde r1'

        # ── B. Un segundo despliegue igual ──────────────────────────────────
        Write-Host "==> B. Segundo despliegue" -ForegroundColor Cyan
        Add-Content (Join-Path $project 'server.js') '// segundo'
        $r2 = Commit 'segundo'
        $out = Invoke-Publish @{ Apply = $true; AutoApprove = $true }
        Check ($out -notmatch 'EXCEPCION') 'el despliegue termina bien'
        Check (((Current) -eq $r2) -and ((Get-LiveRelease) -eq $r2)) "current y el proceso -> $r2"

        # ── C. Rollback a un release sin cwd en su ecosystem: no procede ────
        Write-Host "==> C. Rollback a un release cuyo ecosystem no declara cwd" -ForegroundColor Cyan
        $ecoR1 = "/opt/app/$APP/releases/$r1/ecosystem.config.js"
        Invoke-InContainer -AsDeploy "cp $ecoR1 /tmp/eco-r1.bak && echo 'module.exports = { apps: [{ name: `"$APP`", script: `"server.js`" }] };' > $ecoR1" | Out-Null
        $pidR2 = Get-Pid
        $histBefore = (Get-ServerHistory).Count
        $plan = Invoke-Publish @{ RollbackTo = $r1; Plan = $true }
        $row = ($plan -split "`n" | Where-Object { $_ -match 'Ecosystem' }) -join ' '
        Write-Host "    $row" -ForegroundColor DarkGray
        Check ($row -match "${APP}: sin cwd") 'el plan del rollback nombra la app sin cwd'
        Check ($plan -notmatch 'Para hacerlo:') 'y no ofrece el -Apply'
        $out = Invoke-Publish @{ RollbackTo = $r1; Apply = $true; AutoApprove = $true }
        $err = ($out -split "`n" | Where-Object { $_ -match '^EXCEPCION' }) -join ' '
        Write-Host "    $err" -ForegroundColor DarkGray
        Check ($err -match 'No se puede volver atrás' -and $out -match 'Ecosystem') '-Apply se niega por el ecosystem'
        Check ((Current) -eq $r2) 'current quedó en r2'
        Check ((Get-Pid) -eq $pidR2) 'el proceso de r2 no se tocó (mismo pid)'
        Check ((Get-ServerHistory).Count -eq $histBefore) 'nada quedó en el historial'
        Check ((Served) -match [regex]::Escape("`"release`":`"$r2`"")) 'y responde r2'
        Invoke-InContainer -AsDeploy "cp /tmp/eco-r1.bak $ecoR1" | Out-Null

        # ── G. La vuelta de un rollback que no verificó, desde un origen anclado ──
        # r2 tiene ahora un ecosystem sin cwd (como uno desplegado antes de esta regla) y r1 no
        # pasa el healthcheck: el rollback vuelve a r2, y esa vuelta no se puede negar.
        Write-Host "==> G. Vuelta automática a un release cuyo ecosystem no declara cwd" -ForegroundColor Cyan
        $ecoR2 = "/opt/app/$APP/releases/$r2/ecosystem.config.js"
        $srvR1 = "/opt/app/$APP/releases/$r1/server.js"
        Invoke-InContainer -AsDeploy ("cp $ecoR2 /tmp/eco-r2.bak && echo 'module.exports = { apps: [{ name: `"$APP`", script: `"server.js`" }] };' > $ecoR2 && " +
            "cp $srvR1 /tmp/srv-r1.bak && sed -i '1i process.exit(1);' $srvR1") | Out-Null
        $outG = Invoke-Publish @{ RollbackTo = $r1; Apply = $true; AutoApprove = $true }
        $err = (($outG -split 'EXCEPCION: ', 2) + @(''))[1]
        Write-Host "    $err" -ForegroundColor DarkGray
        Check ($err -match "Se volvió a $([regex]::Escape($r2))") 'el rollback no verificó y volvió a r2'
        Check ($err -notmatch 'pm2 no se tocó') 'la vuelta no se negó'
        Check ($outG -match 'AVISO: ecosystem\.config\.js no declara un cwd') 'avisó del ecosystem sin cwd'
        Check ((Current) -eq $r2) 'current quedó en r2'
        Check ((Get-LiveRelease) -eq $r2) 'el proceso vivo corre desde r2'
        Check ((Served) -match [regex]::Escape("`"release`":`"$r2`"")) 'y responde r2'
        Invoke-InContainer -AsDeploy "cp /tmp/eco-r2.bak $ecoR2 && cp /tmp/srv-r1.bak $srvR1" | Out-Null

        # ── D. .js sin cwd: el servidor se niega antes de mover current ─────
        Write-Host "==> D. ecosystem.config.js sin cwd" -ForegroundColor Cyan
        Set-Content $ecoJs "module.exports = { apps: [{ name: `"$APP`", script: `"server.js`" }] };"
        $r3 = Commit 'sin cwd'
        $plan = Invoke-Publish @{ Plan = $true }
        Check ($plan -match 'Ecosystem:\s+ecosystem\.config\.js es código') 'el plan avisa que lo evalúa el servidor'
        $pidBefore = Get-Pid
        $histBefore = (Get-ServerHistory).Count
        $out = Invoke-Publish @{ Apply = $true; AutoApprove = $true }
        Write-Host (($out -split "`n" | Select-String -Pattern 'cwd|current|EXCEPCION') -join "`n") -ForegroundColor DarkGray
        Check ($out -match "EXCEPCION: No se instaló: el ecosystem del release no declara un cwd") 'el despliegue falla y dice por qué'
        Check ($out -match "  - ${APP}: sin cwd") 'la salida nombra la app sin cwd'
        Check ($out -match [regex]::Escape("declare cwd: '$CURRENT'") -and $out -match 'runtime\.processes') 'y da las dos correcciones'
        Check ($out -match "No se movió 'current' \(sigue en $([regex]::Escape($r2))") 'y dice que current sigue en r2'
        Check ((Current) -eq $r2) 'current sigue en r2'
        Check ((Get-Pid) -eq $pidBefore) 'el proceso que corría no se tocó (mismo pid)'
        Check ((Served) -match [regex]::Escape("`"release`":`"$r2`"")) 'y sigue respondiendo r2'
        Check ((Get-ServerHistory).Count -eq $histBefore) 'nada quedó en el historial'

        # ── D2. El listado solo evalúa el ecosystem del destino de un rollback ─
        # Un .cjs en r3 (gana sobre su .js) deja una marca si alguien lo evalúa.
        Write-Host "==> D2. El listado no evalúa el ecosystem de los releases que no son el destino" -ForegroundColor Cyan
        $mark = '/tmp/eco-evaluado-r3'
        Invoke-InContainer -AsDeploy ("rm -f $mark && echo 'require(`"fs`").writeFileSync(`"$mark`", `"1`"); " +
            "module.exports = { apps: [{ name: `"$APP`", script: `"server.js`", cwd: `"$CURRENT`" }] };' > /opt/app/$APP/releases/$r3/ecosystem.config.cjs") | Out-Null
        $marked = { (Invoke-InContainer "test -e $mark && echo si || echo no") -eq 'si' }
        $null = Invoke-Publish @{ ShowReleases = $true }
        Check (-not (& $marked)) '-ShowReleases no evalúa ningún ecosystem'
        $null = Invoke-Publish @{ RollbackTo = $r1; Plan = $true }
        Check (-not (& $marked)) 'el plan de un rollback a r1 no evalúa el de r3'
        $null = Invoke-Publish @{ RollbackTo = $r3; Plan = $true }
        Check (& $marked) 'el plan de un rollback a r3 sí evalúa el suyo'
        Invoke-InContainer -AsDeploy "rm -f $mark /opt/app/$APP/releases/$r3/ecosystem.config.cjs" | Out-Null

        # ── E. .json con dos apps, una sin cwd: no se sube nada ─────────────
        Write-Host "==> E. ecosystem.config.json con una app sin cwd" -ForegroundColor Cyan
        Remove-Item $ecoJs
        $ecoJson = Join-Path $project 'ecosystem.config.json'
        Set-Content $ecoJson "{ `"apps`": [ { `"name`": `"$APP`", `"script`": `"server.js`", `"cwd`": `"$CURRENT`" }, { `"name`": `"$APP-worker`", `"script`": `"worker.js`" } ] }"
        $r4 = Commit 'json sin cwd en el worker'
        $plan = Invoke-Publish @{ Plan = $true }
        $row = ($plan -split "`n" | Where-Object { $_ -match '^\s*Ecosystem:' }) -join ' '
        Write-Host "    $row" -ForegroundColor DarkGray
        Check ($row -match 'BLOQUEANTE' -and $row -match "$APP-worker \(sin cwd\)") 'el plan lo marca BLOQUEANTE y nombra la app'
        Check ($row -notmatch "$APP \(") 'y no nombra la que sí tiene cwd'
        $out = Invoke-Publish @{ Apply = $true; AutoApprove = $true }
        Check ($out -match 'EXCEPCION: Publish-NodeApi no despliega: ecosystem\.config\.json no declara un cwd') '-Apply se niega'
        Check ($out -notmatch 'Instalando release') 'antes de instalar'
        Check ((Invoke-InContainer "test -e /opt/app/$APP/releases/$r4 && echo si || echo no") -eq 'no') 'y antes de subir: el release no existe en el servidor'
        Check (((Current) -eq $r2) -and ((Get-Pid) -eq $pidBefore)) 'current y el proceso siguen igual'

        # ── F. El mismo .json con cwd en las dos apps ───────────────────────
        Write-Host "==> F. ecosystem.config.json con cwd en las dos apps" -ForegroundColor Cyan
        Set-Content $ecoJson "{ `"apps`": [ { `"name`": `"$APP`", `"script`": `"server.js`", `"cwd`": `"$CURRENT`" }, { `"name`": `"$APP-worker`", `"script`": `"worker.js`", `"cwd`": `"$CURRENT`" } ] }"
        $r5 = Commit 'json con cwd'
        $plan = Invoke-Publish @{ Plan = $true }
        Check ($plan -match 'Ecosystem:\s+ecosystem\.config\.json, cada app con cwd en') 'el plan lo da por bueno'
        $out = Invoke-Publish @{ Apply = $true; AutoApprove = $true }
        if ($out -match 'EXCEPCION') { Write-Host $out -ForegroundColor DarkGray }
        Check ($out -notmatch 'EXCEPCION') 'el despliegue termina bien'
        Check ((Current) -eq $r5) "current -> $r5"
        Check (((Get-PmCwd) -eq $CURRENT) -and ((Get-PmCwd "$APP-worker") -eq $CURRENT)) 'las dos apps con cwd = current'
        Check ((Get-LiveRelease "$APP-worker") -eq $r5) 'el worker corre desde el release nuevo'
        Check ((Served) -match [regex]::Escape("`"release`":`"$r5`"")) "responde $r5"

        # ── H. .json con BOM, comentarios y comas finales ───────────────────
        Write-Host "==> H. ecosystem.config.json con BOM y comentarios" -ForegroundColor Cyan
        $jsonH = "{`n  // la api y su worker`n  `"apps`": [`n    { `"name`": `"$APP`", `"script`": `"server.js`", `"cwd`": `"$CURRENT`", },`n" +
                 "    { `"name`": `"$APP-worker`", `"script`": `"worker.js`", `"cwd`": `"$CURRENT`" },`n  ],`n}`n"
        [IO.File]::WriteAllText($ecoJson, $jsonH, [Text.UTF8Encoding]::new($true))
        $r6 = Commit 'json con BOM y comentarios'
        $plan = Invoke-Publish @{ Plan = $true }
        Check ($plan -match 'Ecosystem:\s+ecosystem\.config\.json, cada app con cwd en') 'el plan lo lee como pm2 y lo da por bueno'
        $out = Invoke-Publish @{ Apply = $true; AutoApprove = $true }
        if ($out -match 'EXCEPCION') { Write-Host $out -ForegroundColor DarkGray }
        Check ($out -notmatch 'EXCEPCION') 'el despliegue termina bien'
        Check (((Current) -eq $r6) -and ((Get-PmCwd "$APP-worker") -eq $CURRENT)) "current -> $r6, con cwd = current"
        # El sondeo de procesos de un rollback lee el mismo ecosystem: también como pm2.
        $out = Invoke-Publish @{ RollbackTo = $r5; Apply = $true; AutoApprove = $true }
        Check (($out -notmatch 'EXCEPCION') -and ((Current) -eq $r5)) "el rollback a $r5 verifica"
        $out = Invoke-Publish @{ RollbackTo = $r6; Apply = $true; AutoApprove = $true }
        if ($out -match 'EXCEPCION') { Write-Host $out -ForegroundColor DarkGray }
        Check (($out -notmatch 'EXCEPCION') -and ((Current) -eq $r6)) "y el rollback a $r6 (el .json con BOM) también"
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
Write-Host 'ALL NODEAPI ECOSYSTEM CWD CONTAINER TESTS PASSED' -ForegroundColor Green
