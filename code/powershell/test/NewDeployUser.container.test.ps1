<#
.SYNOPSIS
New-DeployUser de punta a punta (ADR 0024): el cmdlet real contra un contenedor con sshd y sudo.

.DESCRIPTION
Un administrador 'admin' con sudo sin clave entra por el alias 'ctr' de un ssh config temporal
(no se toca ~/.ssh/config ni known_hosts del usuario):

  A. -Plan no cambia nada ni en el servidor ni en el equipo.
  B. -Apply crea 'deploy' sin clave ni sudo, genera la llave, agrega el alias 'ctr-deploy' y
     verifica que 'ssh ctr-deploy' entra y que sudo se niega.
  C. Un segundo -Apply no duplica la llave ni el alias.
  D. Una cuenta existente en el grupo docker bloquea -Apply con el comando para quitarla, sin
     cambiar nada.
  E. Un administrador cuyo sudo pide clave: -Plan lo avisa (no bloquea) y no puede verificar
     las reglas de sudo de la cuenta.
  F. -User elige otro nombre y el alias sigue la convención <vm>-<usuario>.

Opt-in: no lo recoge la corrida Pester de CI (igual que los *.container.test.*).

.NOTES
Requiere: docker, ssh, scp, ssh-keygen. Usa el puerto host 22024.
#>
[CmdletBinding()]
param([int]$SshHostPort = 22024)

$ErrorActionPreference = 'Stop'
$CONTAINER = 'macss-deployuser-test'
$IMG = 'debian:bookworm-slim'
$workDir = Join-Path ([IO.Path]::GetTempPath()) "deployuser-ctr-$([guid]::NewGuid().ToString('N').Substring(0,8))"
$adminKey = Join-Path $workDir 'admin'
$admin2Key = Join-Path $workDir 'admin2'
$cfg = Join-Path $workDir 'config'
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

foreach ($tool in 'docker', 'ssh', 'scp', 'ssh-keygen') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "Falta '$tool' en el PATH." }
}

try {
    New-Item -ItemType Directory -Path $workDir -Force | Out-Null

    # ── Servidor: sshd + sudo, con dos administradores ──────────────────────
    docker rm -f $CONTAINER 2>$null | Out-Null
    Write-Host "==> Arrancando servidor ($IMG) en 127.0.0.1:$SshHostPort..." -ForegroundColor Cyan
    docker run -d --name $CONTAINER -p "${SshHostPort}:22" $IMG sleep infinity | Out-Null
    Invoke-InContainer 'apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server sudo >/dev/null' | Out-Null
    & ssh-keygen -t ed25519 -N '' -f $adminKey -q
    & ssh-keygen -t ed25519 -N '' -f $admin2Key -q
    Invoke-InContainer @'
mkdir -p /run/sshd
groupadd docker
for a in admin admin2; do
  useradd -m -s /bin/bash "$a"
  echo "$a:clave-de-prueba" | chpasswd
  mkdir -p "/home/$a/.ssh" && chmod 700 "/home/$a/.ssh"
done
echo 'admin ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/admin
echo 'admin2 ALL=(ALL) ALL' > /etc/sudoers.d/admin2
chmod 440 /etc/sudoers.d/admin /etc/sudoers.d/admin2
'@ | Out-Null
    foreach ($a in 'admin', 'admin2') {
        docker cp "$(Join-Path $workDir $a).pub" "${CONTAINER}:/home/$a/.ssh/authorized_keys" | Out-Null
        Invoke-InContainer "chmod 600 /home/$a/.ssh/authorized_keys && chown -R ${a}:${a} /home/$a/.ssh" | Out-Null
    }
    docker exec -d $CONTAINER /usr/sbin/sshd -D
    Start-Sleep -Seconds 2

    $known = Join-Path $workDir 'known_hosts'
    Set-Content -Path $cfg -Value @(
        'Host ctr'
        '    HostName 127.0.0.1'
        '    User admin'
        "    Port $SshHostPort"
        "    IdentityFile $adminKey"
        '    IdentitiesOnly yes'
        ''
        'Host ctr2'
        '    HostName 127.0.0.1'
        '    User admin2'
        "    Port $SshHostPort"
        "    IdentityFile $admin2Key"
        '    IdentitiesOnly yes'
        ''
        'Host *'
        "    UserKnownHostsFile $known"
        '    StrictHostKeyChecking accept-new'
    )
    $hello = & ssh -F $cfg -o BatchMode=yes ctr 'echo READY' 2>&1
    if (($hello -join ' ') -notmatch 'READY') { throw "SSH al contenedor no funciona: $hello" }

    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    $deployKey = Join-Path $workDir 'ctr-deploy'

    # ── A. -Plan no cambia nada ─────────────────────────────────────────────
    Write-Host "==> A. -Plan" -ForegroundColor Cyan
    $before = Get-Content $cfg -Raw
    $out = (New-DeployUser -Server ctr -Plan -SshConfigPath $cfg 6>&1 | Out-String)
    Check ($out -match "no existe: se creará") 'el plan dice que creará la cuenta'
    Check ($out -match 'ctr-deploy') 'el plan nombra el alias ctr-deploy'
    Check ((Invoke-InContainer 'getent passwd deploy >/dev/null && echo SI || echo NO') -eq 'NO') 'la cuenta no se creó'
    Check (-not (Test-Path $deployKey)) 'no se generó la llave'
    Check ((Get-Content $cfg -Raw) -eq $before) 'el ssh config no cambió'

    # ── B. -Apply crea todo y verifica ──────────────────────────────────────
    Write-Host "==> B. -Apply" -ForegroundColor Cyan
    $res = New-DeployUser -Server ctr -Apply -AutoApprove -SshConfigPath $cfg 6>$null
    Check ($res.Verified -and $res.Alias -eq 'ctr-deploy' -and $res.User -eq 'deploy') 'devuelve el resultado verificado'
    Check ((Test-Path $deployKey) -and (Test-Path "$deployKey.pub")) 'generó la llave ctr-deploy'
    Check ((Get-Content $cfg -Raw) -match '(?m)^Host ctr-deploy\s*$') 'agregó el alias ctr-deploy'
    Check (((& ssh -F $cfg -o BatchMode=yes ctr-deploy 'id -un') | Out-String).Trim() -eq 'deploy') 'ssh ctr-deploy entra como deploy'
    $sudoOut = (& ssh -F $cfg -o BatchMode=yes ctr-deploy 'sudo -n true 2>/dev/null && echo SUDO || echo NOSUDO') | Out-String
    Check ($sudoOut.Trim() -eq 'NOSUDO') 'deploy no puede usar sudo'
    Check ((Invoke-InContainer 'getent shadow deploy | cut -d: -f2') -eq '*') 'deploy no tiene clave'
    Check ((Invoke-InContainer 'id -nG deploy') -eq 'deploy') 'deploy solo está en su grupo'
    Check ((Invoke-InContainer 'stat -c %a:%U /home/deploy/.ssh /home/deploy/.ssh/authorized_keys') -join ' ' -eq '700:deploy 600:deploy') 'permisos de .ssh correctos'

    # ── C. Idempotente ──────────────────────────────────────────────────────
    Write-Host "==> C. Segundo -Apply" -ForegroundColor Cyan
    $out = (New-DeployUser -Server ctr -Plan -SshConfigPath $cfg 6>&1 | Out-String)
    Check ($out -match 'ya autorizada' -and $out -match 'ya existe y coincide' -and $out -match 'se reutiliza') 'el plan ve todo hecho'
    $res = New-DeployUser -Server ctr -Apply -AutoApprove -SshConfigPath $cfg 6>$null
    Check $res.Verified 'el segundo -Apply verifica'
    Check ((Invoke-InContainer 'wc -l < /home/deploy/.ssh/authorized_keys').Trim() -eq '1') 'la llave no se duplicó'
    Check (([regex]::Matches((Get-Content $cfg -Raw), '(?m)^Host ctr-deploy\s*$')).Count -eq 1) 'el alias no se duplicó'

    # ── D. Cuenta existente con derechos de administración ─────────────────
    Write-Host "==> D. Cuenta en el grupo docker" -ForegroundColor Cyan
    Invoke-InContainer 'useradd -m -s /bin/bash -G docker svc' | Out-Null
    $err = $null
    try { New-DeployUser -Server ctr -User svc -Apply -AutoApprove -SshConfigPath $cfg 6>$null | Out-Null } catch { $err = $_.Exception.Message }
    Check ($err -match 'sudo gpasswd -d svc docker') 'se detiene con el comando para quitar docker'
    Check ((Invoke-InContainer 'id -nG svc') -match 'docker') 'no cambió la cuenta'
    Check (-not ((Get-Content $cfg -Raw) -match '(?m)^Host ctr-svc\s*$')) 'no agregó el alias'
    Check (-not (Test-Path (Join-Path $workDir 'ctr-svc'))) 'no generó la llave'

    # ── E. Administrador con sudo que pide clave ────────────────────────────
    Write-Host "==> E. sudo con clave" -ForegroundColor Cyan
    $out = (New-DeployUser -Server ctr2 -User otro -Plan -SshConfigPath $cfg 6>&1 | Out-String)
    Check ($out -match 'pedirá la clave de sudo') 'avisa que -Apply pedirá la clave'
    $out = (New-DeployUser -Server ctr2 -Plan -SshConfigPath $cfg 6>&1 | Out-String)
    Check ($out -match 'no verificable sin sudo') 'las reglas de sudo de deploy quedan para -Apply'

    # ── F. Otro nombre con -User ────────────────────────────────────────────
    Write-Host "==> F. -User svc-web" -ForegroundColor Cyan
    $res = New-DeployUser -Server ctr -User svc-web -Apply -AutoApprove -SshConfigPath $cfg 6>$null
    Check ($res.Alias -eq 'ctr-svc-web' -and $res.Verified) 'crea svc-web con el alias ctr-svc-web'
    Check (((& ssh -F $cfg -o BatchMode=yes ctr-svc-web 'id -un') | Out-String).Trim() -eq 'svc-web') 'ssh ctr-svc-web entra como svc-web'
}
finally {
    docker rm -f $CONTAINER 2>$null | Out-Null
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failures -gt 0) { Write-Host "FAILED: $script:failures check(s)" -ForegroundColor Red; exit 1 }
Write-Host "ALL PASSED" -ForegroundColor Green
