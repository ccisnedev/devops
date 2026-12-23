<#
.SYNOPSIS
Creates a server's deploy service account (no sudo, key-only login), its key and its
`<vm>-<user>` alias, through the administrator's alias. Plan/Apply (ADR 0024).

.DESCRIPTION
The administrator keeps working with their own alias (with sudo). Deploys use a separate
account that can only write what it owns (ADR 0023 §7):

  - account `deploy` (or -User), created with useradd, with a home, bash and NO password:
    it logs in only with its SSH key and could never answer a sudo prompt;
  - outside the sudo, wheel, admin and docker groups and without sudoers rules (docker is
    equivalent to root). An existing account with those rights is a blocker: the cmdlet says
    what to remove and never changes it by itself;
  - a dedicated key per server at ~/.ssh/<vm>-<user> (revoking one server leaves the rest);
  - an alias `<vm>-<user>` in ~/.ssh/config, with the administrator alias' HostName and Port.

-Plan only reads (on the server it uses `sudo -n`, which never prompts). -Apply runs the
creation and the key install in ONE connection through the administrator alias, with a tty
so sudo can ask for the administrator's password when it needs one, then verifies as the new
account that the login works and that sudo is refused. Everything is idempotent.

Per-app preparation (folders under /opt/app or /var/www, nginx sites) is not done here: it
belongs to each app, and the -Plan of Publish-* shows the exact command.

.PARAMETER Server
Administrator alias in ~/.ssh/config (an account with sudo). The new alias is <Server>-<User>.

.PARAMETER User
Deploy account name. Default 'deploy' (the convention); use another only when 'deploy' is
taken or a policy requires another name.

.PARAMETER Plan
Show what -Apply would do, with the real state of the server, without changing anything.

.PARAMETER Apply
Create what is missing and verify. Shows the same plan and asks for confirmation.

.PARAMETER AutoApprove
Skip the confirmation (unattended use).

.PARAMETER SshConfigPath
ssh config file to read the administrator alias from and to add the new alias to.
Default ~/.ssh/config.

.PARAMETER KeyPath
Private key path. Default: next to the ssh config, named <Server>-<User>. Reused if it exists.

.EXAMPLE
New-DeployUser -Server web -Plan
New-DeployUser -Server web -Apply
# then: ssh web-deploy

.EXAMPLE
New-DeployUser -Server web -User svc-web -Apply   # alias web-svc-web
#>
function New-DeployUser {
    [CmdletBinding(DefaultParameterSetName = 'Plan')]
    param(
        [Parameter(Mandatory)][string]$Server,
        [string]$User = 'deploy',

        [Parameter(Mandatory, ParameterSetName = 'Plan')][switch]$Plan,
        [Parameter(Mandatory, ParameterSetName = 'Apply')][switch]$Apply,
        [Parameter(ParameterSetName = 'Apply')][switch]$AutoApprove,

        [string]$SshConfigPath,
        [string]$KeyPath
    )
    $ErrorActionPreference = 'Stop'
    Show-MacssBanner -Title 'New-DeployUser'

    if (-not $SshConfigPath) { $SshConfigPath = Join-Path (Get-SshUserDir) 'config' }
    $target = Resolve-DeployUserTarget -Server $Server -User $User -ConfigPath $SshConfigPath -KeyPath $KeyPath

    # ── Plan (común a -Plan y -Apply) ───────────────────────
    $local = Get-DeployUserLocalState -Target $target
    $probeScript = Get-BashScript -ScriptName 'Probe-DeployUser.sh' -Placeholders @{
        '__DEPLOY_USER__' = $target.DeployUser
        '__KEY_BLOB__'    = $local.KeyBlob
    }
    $probeRun = Invoke-SshAliasScript -Alias $target.AdminAlias -ConfigPath $target.ConfigPath `
        -ScriptContent $probeScript -Capture -Prefix 'macss_deployuser_probe_'
    $probe = ConvertFrom-DeployUserProbe -Lines $probeRun.Lines
    if (-not $probe.Reached) {
        Write-Host ("  ssh $($target.AdminAlias): " + (($probeRun.Lines | Select-Object -Last 3) -join ' | ')) -ForegroundColor Red
    }
    $deployPlan = ConvertTo-DeployUserPlan -Target $target -Local $local -Probe $probe

    if ($PSCmdlet.ParameterSetName -eq 'Plan') {
        Write-Host "  Modo: SOLO REPORTE (no se realizarán cambios)" -ForegroundColor Yellow
        Show-DeployPlan -Plan $deployPlan
        return
    }

    Show-DeployPlan -Plan $deployPlan
    $blockers = @(Get-DeployPlanBlocker -Plan $deployPlan)
    if ($blockers.Count -gt 0) {
        throw ("El plan reporta $($blockers.Count) problema(s); no se cambió nada:`n  - " + ($blockers -join "`n  - "))
    }
    if (-not (Confirm-MacssChange -Action "Crear o completar la cuenta '$($target.DeployUser)' en '$($target.AdminAlias)' y el alias '$($target.DeployAlias)'" -AutoApprove:$AutoApprove)) {
        Write-Host "  Apply cancelado." -ForegroundColor Yellow
        return
    }

    # ── 1. Llave local ──────────────────────────────────────
    if ($local.KeyState -eq 'missing') {
        $comment = "$($target.DeployUser)@$($target.AdminAlias)-$(Get-Date -Format 'yyyyMMdd')"
        Write-Host "  Generando llave: $($target.KeyPath)" -ForegroundColor DarkGray
        $key = New-SshKeyPair -Path $target.KeyPath -Comment $comment
        $pub = $key.PublicKey
    } else {
        Protect-SshPrivateKey -Path $target.KeyPath
        $pub = (Get-Content "$($target.KeyPath).pub" -Raw).Trim()
    }
    $fingerprint = Get-SshKeyFingerprint -PublicKeyPath "$($target.KeyPath).pub"

    # ── 2. Cuenta + llave autorizada, en una sola conexión ──
    $useSudo = $(if ($probe.AdminSudo -eq 'root') { '0' } else { '1' })
    $remote = (Get-BashScript -ScriptName 'New-DeployUser.sh' -Placeholders @{
            '__DEPLOY_USER__' = $target.DeployUser
            '__USE_SUDO__'    = $useSudo
        }) + "`n" + (Get-BashScript -ScriptName 'Install-AuthorizedKey.sh' -Placeholders @{
            '__TARGET_USER__' = $target.DeployUser
            '__PUBKEY__'      = $pub
            '__USE_SUDO__'    = $useSudo
        })
    $needsPrompt = $probe.AdminSudo -eq 'password'
    if ($needsPrompt) { Write-Host "  sudo pedirá la clave de '$($target.AdminUser)' en el servidor." -ForegroundColor Yellow }
    Write-Host "  Preparando la cuenta '$($target.DeployUser)' vía '$($target.AdminAlias)'..." -ForegroundColor DarkGray
    Invoke-SshAliasScript -Alias $target.AdminAlias -ConfigPath $target.ConfigPath -ScriptContent $remote `
        -Tty:$needsPrompt -Prefix 'macss_deployuser_apply_'
    $rc = $LASTEXITCODE
    if ($rc -ne 0) { throw "La preparación de la cuenta falló en el servidor (exit $rc). No se agregó el alias." }

    # ── 3. Alias local ──────────────────────────────────────
    if ($local.AliasState -eq 'missing') {
        $cfg = Add-SshConfigHost -ConfigPath $target.ConfigPath -Alias $target.DeployAlias -HostName $target.HostName `
            -User $target.DeployUser -Port $target.Port -IdentityFile $target.KeyPath
        Write-Host "  ssh config: $($cfg.Action) Host '$($target.DeployAlias)'" -ForegroundColor DarkGray
    }

    # ── 4. Verificación, como la cuenta nueva ───────────────
    $check = Invoke-SshAliasScript -Alias $target.DeployAlias -ConfigPath $target.ConfigPath -BatchMode -Capture `
        -Prefix 'macss_deployuser_verify_' -ScriptContent 'echo "WHOAMI:$(id -un)"; if sudo -n true 2>/dev/null; then echo SUDO:yes; else echo SUDO:no; fi'
    $who = ($check.Lines | Where-Object { $_ -match '^WHOAMI:' } | Select-Object -First 1) -replace '^WHOAMI:', ''
    $sudo = ($check.Lines | Where-Object { $_ -match '^SUDO:' } | Select-Object -First 1) -replace '^SUDO:', ''
    if ($check.ExitCode -ne 0 -or $who -ne $target.DeployUser) {
        throw "La cuenta quedó creada, pero 'ssh $($target.DeployAlias)' no entra como '$($target.DeployUser)': $(($check.Lines | Select-Object -Last 3) -join ' | ')"
    }
    if ($sudo -ne 'no') {
        throw "'$($target.DeployUser)' puede usar sudo sin clave: no es una cuenta de despliegue segura. Quite la regla (sudo -l -U $($target.DeployUser))."
    }
    Write-Host "  OK: ssh $($target.DeployAlias) entra como '$($target.DeployUser)', sin sudo." -ForegroundColor Green
    Write-Host ""

    return [pscustomobject]@{
        Server      = $target.AdminAlias
        User        = $target.DeployUser
        Alias       = $target.DeployAlias
        KeyPath     = $target.KeyPath
        Fingerprint = $fingerprint
        Verified    = $true
    }
}
