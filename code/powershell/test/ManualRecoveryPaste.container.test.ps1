<#
.SYNOPSIS
Los comandos manuales que imprime el error de un rollback (symlink y reinicio) se pegan tal cual en
PowerShell 7 y en Windows PowerShell 5.1 (ADR 0026 §8, ADR 0027 §7).

.DESCRIPTION
El mensaje sale del flujo real de Publish-NodeApi -RollbackTo -Apply (Invoke-NodeApiReleaseCommand)
con el transporte simulado: el sondeo dice que el release de origen tiene en su nombre un espacio,
una comilla simple, un $, una comilla doble, un acento grave o un ';'; el reinicio del destino falla
y la vuelta automática también. Cada comando del mensaje se pega en pwsh y en powershell.exe (el
texto, con Invoke-Expression, y 'ssh' apuntando a un ssh config temporal) contra un contenedor con
sshd, node y pm2:

  A. El comando del symlink deja 'current' en el release de origen (readlink -f), con cada valor.
  B. Con useSudo, en un directorio de la app que el usuario de despliegue no puede escribir.
  C. El reinicio, con y sin ecosystem, deja el proceso corriendo desde ese release, también con el
     nombre de la app, su directorio y el entrypoint con esos caracteres.
  D. Ningún valor ejecuta nada en el servidor ('$(touch PWNED)', '; touch PWNED').

En Windows PowerShell 5.1 una comilla doble dentro de un argumento no se escapa al pasárselo a
ssh.exe (pwsh 7 sí lo hace): un comando que la lleve llega partido a bash. Por eso se prueba en los
dos.

No se toca ~/.ssh: known_hosts y config van en un directorio temporal.
Opt-in: no lo recoge la corrida Pester de CI (igual que los *.container.test.*).

.NOTES
Requiere: docker, ssh, ssh-keygen y pwsh; en Windows, también powershell.exe (5.1). Usa el puerto
host 22027.
#>
[CmdletBinding()]
param(
    [int]$SshHostPort = 22027,
    [string]$ContainerName = 'macss-manual-paste-test'
)

$ErrorActionPreference = 'Stop'
$CONTAINER = $ContainerName
$IMG = 'node:22-bookworm-slim'
$workDir = Join-Path ([IO.Path]::GetTempPath()) "manual-paste-$([guid]::NewGuid().ToString('N').Substring(0,8))"
$keyPath = Join-Path $workDir 'id_ed25519'
$cfg = Join-Path $workDir 'config'
$script:failures = 0

function Fail($msg) { Write-Host "  FAIL: $msg" -ForegroundColor Red; $script:failures++ }
function Pass($msg) { Write-Host "  ok: $msg" -ForegroundColor Green }
function Check([bool]$cond, [string]$what) { if ($cond) { Pass $what } else { Fail $what } }

function ConvertTo-B64([string]$Value) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Value)) }

# Cada valor de -Vars llega en base64 como <NOMBRE>_B64 y el script lo lee con 'b "$<NOMBRE>_B64"':
# así un nombre con comillas no depende de cómo se citan los argumentos de docker.
function Invoke-InContainer([string]$Script, [hashtable]$Vars = @{}, [switch]$AsDeploy, [switch]$AllowFail) {
    $lf = "b() { printf %s `"`$1`" | base64 -d; }`n" + (($Script -replace "`r`n", "`n") -replace "`r", "`n")
    $envArgs = @($Vars.Keys | ForEach-Object { '-e'; "$($_)_B64=$(ConvertTo-B64 $Vars[$_])" })
    $out = if ($AsDeploy) { docker exec -u deploy -e HOME=/home/deploy @envArgs $CONTAINER bash -c $lf }
           else { docker exec @envArgs $CONTAINER bash -c $lf }
    if ($LASTEXITCODE -ne 0 -and -not $AllowFail) { throw "docker exec falló (exit $LASTEXITCODE): $lf" }
    return $out
}

# Pega $Text en el motor: lo que haría quien copia el comando del error a la consola. 'ssh' es una
# función que solo agrega -F con el config temporal; los argumentos llegan a ssh.exe igual que si
# se escribiera 'ssh' a secas.
function Invoke-Pasted([string]$Engine, [string]$Text) {
    $file = Join-Path $workDir "paste-$([guid]::NewGuid().ToString('N').Substring(0,8)).txt"
    [IO.File]::WriteAllText($file, $Text)
    $q = { param($s) "'" + $s.Replace("'", "''") + "'" }
    $runner = @(
        "function ssh { & $(& $q $sshExe) -F $(& $q $cfg) @args }"
        "`$text = [IO.File]::ReadAllText($(& $q $file))"
        '$t = $null; $e = $null'
        '[void][System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$t, [ref]$e)'
        'if ($e.Count -gt 0) { [Console]::Out.WriteLine("PARSE: $($e[0].Message)"); exit 97 }'
        '$global:LASTEXITCODE = 96'
        'Invoke-Expression $text'
        'exit $LASTEXITCODE'
    ) -join "`n"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($runner))
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & $Engine -NoProfile -NonInteractive -EncodedCommand $enc 2>&1 } finally { $ErrorActionPreference = $prev }
    [pscustomobject]@{ Code = $LASTEXITCODE; Out = (@($out | ForEach-Object { "$_" }) -join "`n") }
}

$module = $null
# El mensaje real del error cuando el rollback a 'base' no verifica y la vuelta a $From tampoco
# puede mover 'current': Invoke-NodeApiReleaseCommand con el config, el ssh y el transporte
# simulados en el scope del módulo. Devuelve los dos comandos que imprime.
function Get-PrintedRecovery {
    param([string]$Name, [string]$From, [bool]$UseSudo = $false, [string]$Entrypoint = 'server.js',
        [string]$Ecosystem = '', [int]$AppPort = 3101)
    $text = & $module {
        param($Name, $From, $UseSudo, $Entrypoint, $Ecosystem, $AppPort, $Root)
        & {
            $stub = @{
                Config   = [pscustomobject]@{
                    Name = $Name; Entrypoint = $Entrypoint; ProcessManager = 'pm2'; UseSudo = $UseSudo
                    HealthRetries = 1; HealthInterval = 1; BasePath = ''
                }
                Probe    = @(
                    "APPDIR:/opt/app/$Name", "CURRENT:$From", 'PREVIOUS:base', 'HISTORY:1'
                    "REL:base`t2026-12-20T10:00:00Z`thistory`t100`t1.0.0`tok"
                    "REL:$From`t2026-12-21T10:00:00Z`thistory`t100`t1.0.1`tok"
                    foreach ($r in 'base', $From) {
                        "DETAIL:$r`tenv`tfile"; "DETAIL:$r`tenvkeys`tPORT"; "DETAIL:$r`tport`t$AppPort"
                        if ($Ecosystem) { "DETAIL:$r`tecosystem`t$Ecosystem" }
                    }
                )
                Switches = 0
            }
            function Resolve-NodeApiReleaseConfig { $stub.Config }
            function Resolve-DeployTargetFromEnv { 'ctr' }
            function Read-SSHConfig { [pscustomobject]@{ User = 'deploy'; HostName = '192.0.2.10'; Port = 22; IdentityFile = 'k' } }
            function Get-MacssActor { 'test@ctr' }
            function Show-DeployPlan { }
            function Save-DeployPlan { 'plan.md' }
            function Invoke-RemoteScriptCapture { $stub.Probe }
            # El primer cambio (a 'base') sale bien; el reinicio falla y la vuelta también.
            function Invoke-RemoteScript {
                [CmdletBinding()]
                param($ScriptContent, $User, $IP, $Port, $KeyPath, $ScriptPrefix)
                if ($ScriptPrefix -like 'psdevops_switch_*') { $stub.Switches++; if ($stub.Switches -eq 1) { return 0 } }
                return 1
            }
            try {
                Invoke-NodeApiReleaseCommand -Mode RollbackApply -ProjectRoot $Root -EnvFile '.env' -RollbackTo 'base' -AutoApprove 6>$null | Out-Null
                'el rollback no falló'
            } catch { $_.Exception.Message }
        }
    } $Name $From $UseSudo $Entrypoint $Ecosystem $AppPort $workDir
    $m = [regex]::Match("$text", 'a mano: (ssh .+) y después: (ssh .+)$')
    if (-not $m.Success) { throw "El error no trae los comandos manuales: $text" }
    [pscustomobject]@{ Link = $m.Groups[1].Value; Restart = $m.Groups[2].Value }
}

function Set-Current([string]$App, [string]$Release) {
    Invoke-InContainer 'a=$(b "$APP_B64"); ln -sfn "$a/releases/$(b "$REL_B64")" "$a/current"' -Vars @{ APP = $App; REL = $Release } | Out-Null
}
function Get-Current([string]$App) {
    "$(Invoke-InContainer 'readlink -f "$(b "$APP_B64")/current"' -Vars @{ APP = $App })"
}
function Stop-Apps { Invoke-InContainer 'pm2 delete all >/dev/null 2>&1; true' -AsDeploy | Out-Null }
# Lo que responde la app: su process.cwd(), que es la ruta real del release desde el que corre.
function Get-Served([int]$Port) {
    $poll = 'for i in $(seq 1 40); do out=$(curl -fs http://127.0.0.1:{0}/) && {{ printf "%s" "$out"; exit 0; }}; sleep 0.5; done; exit 1' -f $Port
    "$(Invoke-InContainer $poll -AllowFail)"
}

foreach ($tool in 'docker', 'ssh', 'ssh-keygen', 'pwsh') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Falta '$tool' en el PATH." }
}
$sshExe = (Get-Command ssh -CommandType Application | Select-Object -First 1).Source
$engines = [System.Collections.Generic.List[string]]::new()
$engines.Add((Get-Command pwsh -CommandType Application | Select-Object -First 1).Source)
if ([Environment]::OSVersion.Platform -eq 'Win32NT') {
    $winps = Get-Command powershell.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $winps) { throw 'Falta powershell.exe (Windows PowerShell 5.1).' }
    $engines.Add($winps.Source)
} else {
    Write-Host '  (sin Windows PowerShell 5.1 fuera de Windows: solo pwsh)' -ForegroundColor Yellow
}

# Los valores con que se prueba; el último los junta todos.
$rels = @(
    'v1 blue'
    "v1 blue's"
    'v1 $HOME $(touch PWNED)'
    'v1 "blue"'
    '"cafe'
    'v1 `blue`'
    'v1;touch PWNED'
    'v1 \x \"q\"'
    "v1 `"a`" b's `$(touch PWNED) ``y; touch PWNED"
)
$all = $rels[-1]
$eco = "eco `"a`" b's.config.json"
# Sin espacios: pm2 corre con 'bash -c' un script cuya ruta tiene un espacio (no es cosa de las
# comillas). El espacio ya lo prueban los releases.
$oddName = "de`"m`"o's`$v``x;y"
$oddRel = 'v1 "q"'
$oddEntry = "src/`"main`"it's.js"

try {
    New-Item -ItemType Directory -Path $workDir -Force | Out-Null

    # ── Servidor: sshd + node + pm2; deploy con sudo sin clave ──────────────
    docker rm -f $CONTAINER 2>$null | Out-Null
    Write-Host "==> Arrancando servidor ($IMG) en 127.0.0.1:$SshHostPort..." -ForegroundColor Cyan
    docker run -d --name $CONTAINER -p "127.0.0.1:${SshHostPort}:22" $IMG sleep infinity | Out-Null
    Invoke-InContainer 'apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server sudo curl procps >/dev/null && npm install -g pm2 >/dev/null 2>&1' | Out-Null
    Invoke-InContainer @'
mkdir -p /run/sshd
useradd -m -s /bin/bash deploy
echo 'deploy ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/deploy && chmod 440 /etc/sudoers.d/deploy
mkdir -p /home/deploy/.ssh && chmod 700 /home/deploy/.ssh
cat > /root/server.js <<'JS'
require("http").createServer((q, s) => s.end(process.cwd())).listen(+process.env.PORT, "127.0.0.1");
JS
'@ | Out-Null
    & ssh-keygen -t ed25519 -N '' -f $keyPath -q
    docker cp "$keyPath.pub" "${CONTAINER}:/home/deploy/.ssh/authorized_keys" | Out-Null
    Invoke-InContainer 'chmod 600 /home/deploy/.ssh/authorized_keys && chown -R deploy:deploy /home/deploy/.ssh' | Out-Null
    docker exec -d $CONTAINER /usr/sbin/sshd -D
    Start-Sleep -Seconds 2

    Set-Content -Path $cfg -Value @(
        'Host ctr'
        '    HostName 127.0.0.1'
        '    User deploy'
        "    Port $SshHostPort"
        "    IdentityFile $keyPath"
        '    IdentitiesOnly yes'
        '    BatchMode yes'
        "    UserKnownHostsFile $(Join-Path $workDir 'known_hosts')"
        '    StrictHostKeyChecking accept-new'
    )
    $hello = & $sshExe -F $cfg ctr 'echo READY' 2>&1
    if (($hello -join ' ') -notmatch 'READY') { throw "SSH al contenedor no funciona: $hello" }

    # Las apps: demo (del usuario), sudodemo (de root: solo con sudo) y una con nombre y entrypoint raros.
    $mkRelease = @'
a=$(b "$APP_B64"); r=$(b "$REL_B64"); e=$(b "$ENTRY_B64"); eco=$(b "$ECO_B64")
d="$a/releases/$r"
mkdir -p "$(dirname "$d/$e")"
cp /root/server.js "$d/$e"
printf 'PORT=%s\n' "$PORT" > "$d/.env"
[ -z "$eco" ] || b "$ECOJSON_B64" > "$d/$eco"
chown -R "$OWNER:$OWNER" "$a"
'@
    $ecoJson = '{"apps":[{"name":"demo","script":"server.js","cwd":"/opt/app/demo/current","env":{"PORT":"3101"}}]}'
    foreach ($r in @('base') + $rels) {
        Invoke-InContainer ("PORT=3101 OWNER=deploy`n" + $mkRelease) -Vars @{ APP = '/opt/app/demo'; REL = $r; ENTRY = 'server.js'; ECO = $eco; ECOJSON = $ecoJson } | Out-Null
    }
    foreach ($r in 'base', $all, 'v1 "blue"') {
        Invoke-InContainer ("PORT=3103 OWNER=root`n" + $mkRelease) -Vars @{ APP = '/opt/app/sudodemo'; REL = $r; ENTRY = 'server.js'; ECO = ''; ECOJSON = '' } | Out-Null
    }
    foreach ($r in 'base', $oddRel) {
        Invoke-InContainer ("PORT=3102 OWNER=deploy`n" + $mkRelease) -Vars @{ APP = "/opt/app/$oddName"; REL = $r; ENTRY = $oddEntry; ECO = ''; ECOJSON = '' } | Out-Null
    }
    Invoke-InContainer 'chown root:root /opt/app/sudodemo && chmod 755 /opt/app/sudodemo' | Out-Null
    Check ((Invoke-InContainer 'test -w /opt/app/sudodemo && echo SI || echo NO' -AsDeploy) -eq 'NO') 'deploy no puede escribir en /opt/app/sudodemo (el caso B necesita sudo)'

    $module = Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force -PassThru

    foreach ($engine in $engines) {
        $ver = (& $engine -NoProfile -NonInteractive -Command '$PSVersionTable.PSVersion.ToString()') -join ''
        Write-Host "==> $engine ($ver)" -ForegroundColor Cyan

        # ── A. El symlink, con cada valor ───────────────────────────────────
        Write-Host "  A. symlink" -ForegroundColor Cyan
        foreach ($r in $rels) {
            Set-Current '/opt/app/demo' 'base'
            $p = Get-PrintedRecovery -Name 'demo' -From $r
            $run = Invoke-Pasted $engine $p.Link
            $now = Get-Current '/opt/app/demo'
            Check ($run.Code -eq 0 -and $now -ceq "/opt/app/demo/releases/$r") "A/[$ver] '$r': current -> releases/$r (exit $($run.Code); readlink: $now)$(if ($run.Code -ne 0) { "`n$($run.Out)" })"
        }

        # ── B. Con sudo ─────────────────────────────────────────────────────
        Write-Host "  B. symlink con sudo" -ForegroundColor Cyan
        foreach ($r in 'v1 "blue"', $all) {
            Set-Current '/opt/app/sudodemo' 'base'
            $p = Get-PrintedRecovery -Name 'sudodemo' -From $r -UseSudo $true -AppPort 3103
            Check ($p.Link -match "^ssh ctr 'sudo ln -sfn ") "B/[$ver] '$r': el comando usa sudo"
            $run = Invoke-Pasted $engine $p.Link
            $now = Get-Current '/opt/app/sudodemo'
            Check ($run.Code -eq 0 -and $now -ceq "/opt/app/sudodemo/releases/$r") "B/[$ver] '$r': current -> releases/$r (exit $($run.Code); readlink: $now)$(if ($run.Code -ne 0) { "`n$($run.Out)" })"
        }

        # ── C. El reinicio ──────────────────────────────────────────────────
        Write-Host "  C. reinicio" -ForegroundColor Cyan
        $cases = @(
            @{ What = 'sin ecosystem'; Name = 'demo'; App = '/opt/app/demo'; From = $all; Entry = 'server.js'; Eco = ''; Port = 3101 }
            @{ What = 'con ecosystem'; Name = 'demo'; App = '/opt/app/demo'; From = 'v1 "blue"'; Entry = 'server.js'; Eco = $eco; Port = 3101 }
            @{ What = 'nombre, directorio y entrypoint raros'; Name = $oddName; App = "/opt/app/$oddName"; From = $oddRel; Entry = $oddEntry; Eco = ''; Port = 3102 }
        )
        foreach ($c in $cases) {
            Stop-Apps
            Set-Current $c.App 'base'
            $p = Get-PrintedRecovery -Name $c.Name -From $c.From -Entrypoint $c.Entry -Ecosystem $c.Eco -AppPort $c.Port
            $link = Invoke-Pasted $engine $p.Link
            $restart = Invoke-Pasted $engine $p.Restart
            $served = Get-Served $c.Port
            $want = "$($c.App)/releases/$($c.From)"
            Check ($link.Code -eq 0 -and $restart.Code -eq 0 -and $served -ceq $want) ("C/[$ver] $($c.What): corre desde releases/$($c.From) " +
                "(exit $($link.Code)/$($restart.Code); responde: $served)$(if ($restart.Code -ne 0) { "`n$($restart.Out)" })")
        }
        Stop-Apps
    }

    # ── D. Nada se ejecutó ──────────────────────────────────────────────────
    Write-Host "==> D. ningún valor ejecuta nada" -ForegroundColor Cyan
    $pwned = @(Invoke-InContainer 'find / -xdev -name "PWNED*" 2>/dev/null; true')
    Check (@($pwned | Where-Object { $_ }).Count -eq 0) "no se creó ningún PWNED ($($pwned -join ', '))"
}
finally {
    docker rm -f $CONTAINER 2>$null | Out-Null
    if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue }
}

if ($script:failures -gt 0) {
    Write-Host "`n$($script:failures) comprobación(es) fallaron." -ForegroundColor Red
    exit 1
}
Write-Host "`nTodo en verde." -ForegroundColor Green
