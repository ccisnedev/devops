<#
.SYNOPSIS
Retención de releases de Publish-StaticWeb de punta a punta (ADR 0033): el cmdlet real contra un
contenedor con sshd y nginx, desplegando como un usuario sin sudo.

.DESCRIPTION
  A. Sin releases.keep, cuatro despliegues dejan los cuatro releases (regresión: nada se borra).
  B. -PruneReleases sin releases.keep ni -Keep falla y dice cómo declararla.
  C. Con keep: 3, -Plan muestra qué borrará el despliegue y no borra nada.
  D. -Apply despliega y borra exactamente lo que dijo el plan: quedan 3, current y previous entre
     ellos; cada borrado queda en el historial y previous no cambia.
  E. Un despliegue cuya verificación falla no borra nada.
  F. -PruneReleases (plan) y -PruneReleases -Apply borran los mismos releases.
  G. Un release que usa un proceso no se borra.
  H. Con otra operación en curso (bloqueo), -PruneReleases -Apply falla y no borra nada.
  I. -ShowReleases marca lo que borraría -PruneReleases.
  J. Una carpeta .prune-* que dejó un borrado que no terminó: -ShowReleases la muestra y
     -PruneReleases -Apply la barre.
  K. 'current' que llega a un release por otro symlink (current -> live -> releases/X):
     -PruneReleases lo dice y -Apply no borra nada.

Los borrados quedan en .macss/prune.log; el historial no cambia. ssh y scp usan un known_hosts
temporal: la prueba no toca el del usuario.

Opt-in: no lo recoge la corrida Pester de CI (igual que los *.container.test.*).

.NOTES
Requiere: docker, ssh, scp, ssh-keygen, git. Usa el puerto host 22193.
#>
[CmdletBinding()]
param(
    [int]$SshHostPort = 22193,
    [string]$ContainerName = 'macss-staticweb-prune-test'
)

$ErrorActionPreference = 'Stop'
$CONTAINER = $ContainerName
$IMG = 'debian:bookworm-slim'
$HOSTKEY = "[127.0.0.1]:$SshHostPort"
$workDir = Join-Path ([IO.Path]::GetTempPath()) "staticweb-prune-$([guid]::NewGuid().ToString('N').Substring(0,8))"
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

    # ── Servidor: sshd + nginx ──────────────────────────────────────────────
    docker rm -f $CONTAINER 2>$null | Out-Null
    Write-Host "==> Arrancando servidor ($IMG) en 127.0.0.1:$SshHostPort..." -ForegroundColor Cyan
    docker run -d --name $CONTAINER -p "${SshHostPort}:22" $IMG sleep infinity | Out-Null
    Invoke-InContainer 'apt-get -o Acquire::Retries=5 update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y -qq openssh-server nginx-light iproute2 curl procps >/dev/null && rm -f /etc/nginx/sites-enabled/default && nginx' | Out-Null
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
    # Un known_hosts propio de la prueba, con todas las llaves del servidor.
    $knownHosts = Join-Path $workDir 'known_hosts'
    Set-Content -Path $knownHosts -Value @(docker exec $CONTAINER bash -c 'cat /etc/ssh/ssh_host_*_key.pub' |
        ForEach-Object { $f = $_ -split '\s+'; "$HOSTKEY $($f[0]) $($f[1])" })
    # ssh usa el primer valor de cada opción: estas ganan a las que pasa el módulo.
    $sshOpts = @('-o', "UserKnownHostsFile=$($knownHosts -replace '\\', '/')", '-o', 'StrictHostKeyChecking=yes', '-o', 'UpdateHostKeys=no')
    $hello = (& ssh @sshOpts -i $keyPath -p $SshHostPort -o BatchMode=yes deploy@127.0.0.1 'echo READY' 2>&1) -join "`n"
    if ($hello -notmatch 'READY') { throw "SSH al contenedor no funciona: $hello" }

    # ── Módulo, con el destino apuntando al contenedor ──────────────────────
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    $fake = "param(`$HostAlias, `$ConfigPath) @{ HostName = '127.0.0.1'; User = 'deploy'; Port = $SshHostPort; IdentityFile = '$keyPath' }"
    & (Get-Module macss-devops) { param($body) Set-Item -Path function:script:Read-SSHConfig -Value ([scriptblock]::Create($body)) } $fake
    # ssh y scp del módulo, con el known_hosts de la prueba (una función gana a un ejecutable).
    $realSsh = (Get-Command ssh -CommandType Application | Select-Object -First 1).Source
    $realScp = (Get-Command scp -CommandType Application | Select-Object -First 1).Source
    & (Get-Module macss-devops) {
        param($sshExe, $scpExe, $opts)
        Set-Item -Path function:script:ssh -Value ({ & $sshExe @opts @args }.GetNewClosure())
        Set-Item -Path function:script:scp -Value ({ & $scpExe @opts @args }.GetNewClosure())
    } $realSsh $realScp $sshOpts

    # ── Proyecto ────────────────────────────────────────────────────────────
    New-Item -ItemType Directory -Path $project | Out-Null
    Set-Content (Join-Path $project 'package.json') '{"name":"@demo/web","version":"1.0.0"}'
    Set-Content (Join-Path $project '.gitignore') @('.env', '.env.*', 'out/', '.macss/')
    Set-Content (Join-Path $project 'build.ps1') @(
        'New-Item -ItemType Directory -Force out | Out-Null'
        'Set-Content out/index.html "<html>$(git rev-parse --short HEAD)</html>"'
    )
    $yamlBase = @('port: 8090', 'build:', '  command: ./build.ps1', '  output: out', 'routing: spa')
    Set-Content (Join-Path $project 'publish.yaml') $yamlBase
    Set-Content (Join-Path $project '.env') @('MACSS_DEPLOY_SSH_ALIAS=contenedor')
    git -C $project init -q
    git -C $project add -A
    git -C $project -c user.email=t@example.test -c user.name=t commit -q -m init

    # EXTRA: una línea más del server (la prueba E la usa para servir otro manifiesto).
    $siteTemplate = @'
cat > /etc/nginx/sites-available/web <<"NGX"
server {
    listen 127.0.0.1:8090;
    root /var/www/web/current;
    EXTRA
    location / { try_files $uri /index.html; }
}
NGX
nginx -t && nginx -s reload
'@
    # Por stdin: las comillas dobles del JSON no sobreviven como argumento de docker exec.
    function Set-Site([string]$Extra = '') {
        # pwsh termina lo que escribe en stdin con CRLF: la última línea es un comentario.
        $out = (($siteTemplate.Replace('EXTRA', $Extra) -replace "`r", '') + "`n#") | docker exec -i $CONTAINER bash -s 2>&1
        if ($LASTEXITCODE -ne 0) { throw "No se pudo configurar el site de nginx (exit $LASTEXITCODE): $($out -join ' ')" }
    }
    Invoke-InContainer 'install -d -o deploy -g deploy -m 755 /var/www/web && ln -s /etc/nginx/sites-available/web /etc/nginx/sites-enabled/web' | Out-Null
    Set-Site

    function Commit([string]$msg) {
        Add-Content (Join-Path $project 'build.ps1') "# $msg"
        git -C $project -c user.email=t@example.test -c user.name=t commit -q -am $msg
        return "v1.0.0+$((git -C $project rev-parse --short HEAD).Trim())"
    }
    function Deploy { Publish-StaticWeb -Apply -AutoApprove 6>$null 3>$null | Out-Null }
    function Current { (Invoke-InContainer 'basename "$(readlink /var/www/web/current)"') }
    function Get-Releases { @(Invoke-InContainer 'ls -1 /var/www/web/releases' | Sort-Object) }
    function Get-PruneLines { @(Invoke-InContainer "grep -P '\tprune\t' /var/www/web/.macss/prune.log 2>/dev/null || true" | Where-Object { $_ }) }
    function Get-HistoryPrune { @(Invoke-InContainer "grep -P '\tprune\t' /var/www/web/.macss/history || true" | Where-Object { $_ }) }
    function Same([string[]]$a, [string[]]$b) { (@($a | Sort-Object) -join ' ') -eq (@($b | Sort-Object) -join ' ') }

    Push-Location $project
    try {
        # ── A. Sin releases.keep no se borra nada ───────────────────────────
        Write-Host "==> A. Sin releases.keep" -ForegroundColor Cyan
        $r1 = "v1.0.0+$((git -C $project rev-parse --short HEAD).Trim())"
        Deploy
        $r2 = Commit 'r2'; Deploy
        $r3 = Commit 'r3'; Deploy
        $r4 = Commit 'r4'; Deploy
        Check (Same (Get-Releases) @($r1, $r2, $r3, $r4)) 'los cuatro releases siguen en el servidor'
        Check ((Get-PruneLines).Count -eq 0) 'nada en prune.log'

        # ── B. -PruneReleases sin política ──────────────────────────────────
        Write-Host "==> B. -PruneReleases sin releases.keep ni -Keep" -ForegroundColor Cyan
        $err = $null
        try { Publish-StaticWeb -PruneReleases 6>$null | Out-Null } catch { $err = $_.Exception.Message }
        Check ($err -match 'releases\.keep' -and $err -match '-Keep') 'falla y dice cómo declararla'

        # ── C. keep: 3 y -Plan ──────────────────────────────────────────────
        Write-Host "==> C. releases.keep: 3 y -Plan" -ForegroundColor Cyan
        Set-Content (Join-Path $project 'publish.yaml') ($yamlBase + @('releases:', '  keep: 3'))
        $r5 = Commit 'r5 con keep'
        $planOut = (Publish-StaticWeb -Plan 6>&1 | Out-String)
        Check ($planOut -match 'Retención de releases') 'el plan tiene la sección de retención'
        Check ($planOut -match "Borrar $([regex]::Escape($r1))" -and $planOut -match "Borrar $([regex]::Escape($r2))") "el plan borra $r1 y $r2"
        Check ($planOut -notmatch "Borrar $([regex]::Escape($r3))") "el plan conserva $r3"
        Check ($planOut -match 'Se libera') 'el plan dice cuánto se libera'
        Check ((Get-Releases).Count -eq 4) '-Plan no borró nada'

        # ── D. -Apply despliega y borra lo que dijo el plan ─────────────────
        Write-Host "==> D. -Apply con keep: 3" -ForegroundColor Cyan
        Deploy
        Check ((Current) -eq $r5) "current -> $r5"
        Check (Same (Get-Releases) @($r3, $r4, $r5)) "quedan 3: $r3, $r4 (previous) y $r5 (current)"
        $pl = Get-PruneLines
        Check ($pl.Count -eq 2 -and ($pl -join "`n") -match "`tprune`t$([regex]::Escape($r1))`t\.prune-$([regex]::Escape($r1))-\d+-\d+`t" -and ($pl -join "`n") -match "`tprune`t$([regex]::Escape($r2))`t\.prune-$([regex]::Escape($r2))-\d+-\d+`t") 'cada borrado queda en prune.log'
        Check ((Get-HistoryPrune).Count -eq 0) 'el historial no tiene líneas prune'
        $show = (Publish-StaticWeb -ShowReleases 6>&1 | Out-String)
        Check ($show -match "previous: $([regex]::Escape($r4))") 'previous sigue siendo el release anterior'

        # ── E. La verificación falla: no se borra nada ──────────────────────
        Write-Host "==> E. Verificación fallida" -ForegroundColor Cyan
        # nginx sirve el manifiesto del release anterior: el nuevo se instala, pero no verifica.
        Set-Site "location = /macss-release.json { alias /var/www/web/releases/$r5/macss-release.json; }"
        Start-Sleep -Seconds 1
        $r6 = Commit 'r6'
        $err = $null
        try { Publish-StaticWeb -Apply -AutoApprove 6>$null 3>$null | Out-Null } catch { $err = $_.Exception.Message }
        Check ($err -match 'verificación falló') "el despliegue falla en la verificación ($err)"
        Check (Same (Get-Releases) @($r3, $r4, $r5, $r6)) 'no se borró nada: quedan 4'
        Check ((Get-PruneLines).Count -eq 2) 'nada nuevo en prune.log'
        Set-Site

        # ── F. -PruneReleases: plan y apply borran lo mismo ─────────────────
        Write-Host "==> F. -PruneReleases (plan) y -Apply" -ForegroundColor Cyan
        $planOut = (Publish-StaticWeb -PruneReleases 6>&1 | Out-String)
        Check ($planOut -match 'SOLO REPORTE' -and $planOut -match "Borrar $([regex]::Escape($r3))") "el plan borra $r3"
        Check ($planOut -notmatch "Borrar $([regex]::Escape($r4))") "el plan conserva $r4"
        Check ($planOut -match [regex]::Escape('Publish-StaticWeb -EnvFile .env -PruneReleases -Apply')) 'el plan da el comando para hacerlo'
        Check ((Get-Releases).Count -eq 4) 'el plan no borró nada'
        $res = Publish-StaticWeb -PruneReleases -Apply -AutoApprove 6>$null
        Check (Same $res.Pruned @($r3)) "-Apply borró exactamente $r3"
        Check (Same (Get-Releases) @($r4, $r5, $r6)) 'quedan 3'

        # ── G. Un release en uso no se borra ────────────────────────────────
        Write-Host "==> G. Un proceso que corre desde un release viejo" -ForegroundColor Cyan
        docker exec -d -u deploy -w "/var/www/web/releases/$r4" $CONTAINER sleep 300
        Start-Sleep -Seconds 1
        $planOut = (Publish-StaticWeb -PruneReleases -Keep 2 6>&1 | Out-String)
        Check ($planOut -match "$([regex]::Escape($r4)) \(en uso: pid \d+ \(sleep\): directorio de trabajo\)") "el plan conserva $r4 y dice qué lo usa"
        $res = Publish-StaticWeb -PruneReleases -Keep 2 -Apply -AutoApprove 6>$null
        Check (@($res.Pruned).Count -eq 0) 'no borró nada'
        Check ((Get-Releases) -contains $r4) "$r4 sigue en el servidor"
        Invoke-InContainer 'pkill -f "^sleep 300$" || true' | Out-Null
        Start-Sleep -Seconds 1

        # ── H. Bloqueo ──────────────────────────────────────────────────────
        Write-Host "==> H. Otra operación en curso" -ForegroundColor Cyan
        docker exec -d -u deploy $CONTAINER flock /var/www/web/.macss/lock sleep 30
        Start-Sleep -Seconds 1
        $err = $null
        try { Publish-StaticWeb -PruneReleases -Keep 2 -Apply -AutoApprove 6>$null | Out-Null } catch { $err = $_.Exception.Message }
        Check ($err -match 'otra operación') 'falla con el bloqueo tomado'
        Check ((Get-Releases) -contains $r4) 'no borró nada'
        Invoke-InContainer 'pkill -f "^sleep 30$" || true' | Out-Null
        Start-Sleep -Seconds 1

        # ── I. -ShowReleases marca lo que sobra ─────────────────────────────
        Write-Host "==> I. -ShowReleases con releases.keep" -ForegroundColor Cyan
        Set-Content (Join-Path $project 'publish.yaml') ($yamlBase + @('releases:', '  keep: 2'))
        $show = (Publish-StaticWeb -ShowReleases 6>&1 | Out-String)
        Check ($show -match "$([regex]::Escape($r4)).*se borra con -PruneReleases") "marca $r4"
        Check ($show -match [regex]::Escape('Publish-StaticWeb -EnvFile .env -PruneReleases')) 'da el comando del plan'
        Check ((Get-Releases).Count -eq 3) '-ShowReleases no borró nada'

        # ── J. Una carpeta a medio borrar ───────────────────────────────────
        Write-Host "==> J. Una carpeta .prune-* de un borrado que no terminó" -ForegroundColor Cyan
        # Como la deja un borrado que se cortó: con la forma del módulo y registrada en prune.log.
        $stale = '.prune-v0.9.0+abc1234-3999999-100'
        Invoke-InContainer "test ! -d /proc/3999999 && install -d -o deploy -g deploy /var/www/web/releases/$stale && head -c 8192 /dev/zero > /var/www/web/releases/$stale/f && chown deploy:deploy /var/www/web/releases/$stale/f && printf '2026-12-01T10:00:00Z\tprune\tv0.9.0+abc1234\t%s\tt@ctr\n' '$stale' >> /var/www/web/.macss/prune.log" | Out-Null
        # Una hecha a mano: no se lista ni se barre.
        Invoke-InContainer "install -d -o deploy -g deploy /var/www/web/releases/.prune-handmade-3999998" | Out-Null
        $show = (Publish-StaticWeb -ShowReleases 6>&1 | Out-String)
        Check ($show -match "a medio borrar: $([regex]::Escape($stale))") '-ShowReleases la muestra'
        $planOut = (Publish-StaticWeb -PruneReleases 6>&1 | Out-String)
        Check ($planOut -match [regex]::Escape($stale)) 'el plan dice que la barre'
        $res = Publish-StaticWeb -PruneReleases -Apply -AutoApprove 6>$null
        Check (Same $res.Swept @($stale)) '-Apply la barre'
        Check (Same $res.Pruned @($r4)) "y borra $r4 (keep: 2)"
        Check ("$(Invoke-InContainer "ls -A /var/www/web/releases | grep '^\.prune' || true")".Trim() -eq '.prune-handmade-3999998') 'solo queda la hecha a mano'
        Check ($show -notmatch 'prune-handmade') '-ShowReleases no lista la hecha a mano'
        Check ("$(Invoke-InContainer "grep -cP '\tsweep\t$([regex]::Escape($stale))\t' /var/www/web/.macss/prune.log || true")".Trim() -eq '1') 'prune.log registra el barrido'

        # ── K. current por otro symlink ─────────────────────────────────────
        Write-Host "==> K. 'current' que llega a un release por otro symlink" -ForegroundColor Cyan
        Invoke-InContainer "su deploy -c 'ln -sfn /var/www/web/releases/$r6 /var/www/web/live && ln -sfn /var/www/web/live /var/www/web/current'" | Out-Null
        $before = Get-Releases
        $planOut = (Publish-StaticWeb -PruneReleases -Keep 2 6>&1 | Out-String)
        Check ($planOut -match 'no apunta a un release') 'el plan dice que current no es un release'
        $err = $null
        try { Publish-StaticWeb -PruneReleases -Keep 2 -Apply -AutoApprove 6>$null | Out-Null } catch { $err = $_.Exception.Message }
        Check ($err -match 'no apunta a un release') '-Apply falla y dice por qué'
        Check (Same (Get-Releases) $before) 'no borró nada'
        Invoke-InContainer "su deploy -c 'ln -sfn /var/www/web/releases/$r6 /var/www/web/current && rm -f /var/www/web/live'" | Out-Null
    }
    finally { Pop-Location }
}
catch {
    Fail "excepción: $($_.Exception.Message)"
}
finally {
    Write-Host "==> Limpieza..." -ForegroundColor DarkGray
    docker rm -f $CONTAINER 2>$null | Out-Null
    Remove-Module macss-devops -ErrorAction SilentlyContinue
    if (Test-Path $workDir) { Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue }
}

if ($script:failures -gt 0) {
    Write-Host "FALLARON $script:failures ASERCIONES" -ForegroundColor Red
    exit 1
}
Write-Host 'ALL STATICWEB PRUNE CONTAINER TESTS PASSED' -ForegroundColor Green
