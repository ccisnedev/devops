# DeployUserHelpers.ps1
# Helpers for New-DeployUser (ADR 0024): the deploy service account of a server.
#
# Convention (README "Servidores y usuarios de despliegue"):
#   - the administrator keeps their own alias (e.g. `web`), with sudo;
#   - the deploy account is `deploy` unless -User says otherwise, has no sudo and no password;
#   - its alias is `<vm>-<user>` (e.g. `web-deploy`) and its key ~/.ssh/<vm>-<user>.

$script:DeployUserNamePattern = '^[a-z_][a-z0-9_-]{0,31}$'
$script:DeployUserPrivGroups = @('sudo', 'wheel', 'admin', 'docker')

function Resolve-DeployUserTarget {
    <#
    .SYNOPSIS
        Derives everything New-DeployUser needs from the administrator alias. Pure apart
        from reading the ssh config file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][string]$ConfigPath,
        [string]$KeyPath
    )
    if ($User -notmatch $script:DeployUserNamePattern) {
        throw "-User '$User' no es un nombre de usuario Linux válido (minúsculas, dígitos, '_' o '-', hasta 32)."
    }
    $admin = Read-SSHConfig -HostAlias $Server -ConfigPath $ConfigPath
    if ($admin.User -eq $User) {
        throw "El alias '$Server' ya entra como '$User'. -Server debe ser el alias del administrador (con sudo), no el de despliegue."
    }
    $alias = "$Server-$User"
    if (-not $KeyPath) { $KeyPath = Join-Path (Split-Path -Parent $ConfigPath) $alias }
    return [pscustomobject]@{
        AdminAlias = $Server
        AdminUser  = $admin.User
        HostName   = $admin.HostName
        Port       = [int]$admin.Port
        DeployUser = $User
        DeployAlias = $alias
        KeyPath    = $KeyPath
        ConfigPath = $ConfigPath
    }
}

function Get-DeployUserLocalState {
    <#
    .SYNOPSIS
        Local side of the plan: does the key exist, and does the alias exist and match.
    .OUTPUTS
        KeyState: missing | present | broken (private without .pub)
        AliasState: missing | match | mismatch (AliasDetail says what differs)
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Target)

    $keyState = 'missing'; $blob = ''
    if (Test-Path -LiteralPath $Target.KeyPath) {
        if (Test-Path -LiteralPath "$($Target.KeyPath).pub") {
            $keyState = 'present'
            $blob = Get-SshPublicKeyBlob -PublicKey ((Get-Content "$($Target.KeyPath).pub" -Raw).Trim())
        } else {
            $keyState = 'broken'
        }
    }

    $aliasState = 'missing'; $detail = ''
    $existing = $null
    try { $existing = Read-SSHConfig -HostAlias $Target.DeployAlias -ConfigPath $Target.ConfigPath } catch { $existing = $null
        # A block without HostName/User/IdentityFile also throws: treat it as a mismatch, not as missing.
        if ((Test-Path $Target.ConfigPath) -and ((Get-Content $Target.ConfigPath -Raw) -match "(?m)^\s*Host\s+$([regex]::Escape($Target.DeployAlias))\s*$")) {
            $aliasState = 'mismatch'; $detail = 'el bloque está incompleto'
        }
    }
    if ($existing) {
        $diff = @()
        if ($existing.HostName -ne $Target.HostName) { $diff += "HostName $($existing.HostName)" }
        if ($existing.User -ne $Target.DeployUser) { $diff += "User $($existing.User)" }
        if ([int]$existing.Port -ne $Target.Port) { $diff += "Port $($existing.Port)" }
        $want = [IO.Path]::GetFullPath(($Target.KeyPath -replace '^~', (Split-Path -Parent (Split-Path -Parent $Target.ConfigPath))))
        $have = [IO.Path]::GetFullPath(($existing.IdentityFile -replace '^~', (Split-Path -Parent (Split-Path -Parent $Target.ConfigPath))))
        if ($want -ne $have) { $diff += "IdentityFile $($existing.IdentityFile)" }
        if ($diff.Count -eq 0) { $aliasState = 'match' } else { $aliasState = 'mismatch'; $detail = ($diff -join ', ') }
    }
    return [pscustomobject]@{ KeyState = $keyState; KeyBlob = $blob; AliasState = $aliasState; AliasDetail = $detail }
}

function ConvertFrom-DeployUserProbe {
    <#
    .SYNOPSIS
        Parses the KEY:value lines printed by Probe-DeployUser.sh. Pure.
    #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][string[]]$Lines = @())

    $p = [ordered]@{ Reached = $false; Admin = ''; AdminSudo = ''; User = ''; Home = ''; Shell = ''
                     Groups = ''; PrivGroups = @(); Sudoers = ''; AuthKey = '' }
    foreach ($line in $Lines) {
        if ($line -notmatch '^([A-Z]+):(.*)$') { continue }
        $k = $Matches[1]; $v = $Matches[2].Trim()
        switch ($k) {
            'ADMIN'      { $p.Admin = $v; $p.Reached = $true }
            'ADMINSUDO'  { $p.AdminSudo = $v }
            'USER'       { $p.User = $v }
            'HOME'       { $p.Home = $v }
            'SHELL'      { $p.Shell = $v }
            'GROUPS'     { $p.Groups = $v }
            'PRIVGROUPS' { $p.PrivGroups = @($v -split '\s+' | Where-Object { $_ }) }
            'SUDOERS'    { $p.Sudoers = $v }
            'AUTHKEY'    { $p.AuthKey = $v }
        }
    }
    return [pscustomobject]$p
}

function ConvertTo-DeployUserPlan {
    <#
    .SYNOPSIS
        Builds the New-DeployUser plan from the target, the local state and the probe. Pure.
    .DESCRIPTION
        Blockers ('error' rows): the server could not be reached, the administrator has no
        sudo, the account already has administrator rights (groups or sudoers), the alias
        exists with other values, or the key is half there. New-DeployUser never fixes an
        existing account's rights by itself: it says what to remove.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)]$Local,
        [Parameter(Mandatory)]$Probe
    )
    $u = $Target.DeployUser
    $actions = New-Object System.Collections.Generic.List[string]

    $dest = [ordered]@{
        'Servidor'      = "$($Target.HostName):$($Target.Port)"
        'Administrador' = "$($Target.AdminAlias) ($($Target.AdminUser))"
        'Usuario'       = $u
        'Alias nuevo'   = $Target.DeployAlias
    }

    $srv = [ordered]@{}
    if (-not $Probe.Reached) {
        $srv['Conexión'] = New-DeployPlanRow -Level 'error' -Text "no se pudo entrar con 'ssh $($Target.AdminAlias)'"
    } else {
        $srv['Sudo admin'] = switch ($Probe.AdminSudo) {
            'root'     { New-DeployPlanRow -Level 'ok' -Text 'el administrador es root' }
            'nopasswd' { New-DeployPlanRow -Level 'ok' -Text 'sin clave' }
            'password' { New-DeployPlanRow -Level 'warn' -Text '-Apply pedirá la clave de sudo del administrador' }
            default    { New-DeployPlanRow -Level 'error' -Text "'$($Probe.Admin)' no tiene sudo: use el alias de un administrador" }
        }
        if ($Probe.User -eq 'missing') {
            $srv['Cuenta'] = New-DeployPlanRow -Level 'info' -Text "no existe: se creará (home, bash, sin clave)"
            $actions.Add("Crear la cuenta '$u' en el servidor: useradd --create-home --shell /bin/bash, sin clave (solo llave SSH)")
        } else {
            $srv['Cuenta'] = New-DeployPlanRow -Level 'ok' -Text "existe ($($Probe.Home), $($Probe.Shell))"
            $srv['Grupos'] = if ($Probe.PrivGroups.Count -gt 0) {
                $cmds = ($Probe.PrivGroups | ForEach-Object { "sudo gpasswd -d $u $_" }) -join '; '
                New-DeployPlanRow -Level 'error' -Text "tiene derechos de administrador ($($Probe.PrivGroups -join ', ')). Quítelos: $cmds"
            } else {
                New-DeployPlanRow -Level 'ok' -Text "$($Probe.Groups) (ninguno de administración)"
            }
            $srv['Sudoers'] = switch ($Probe.Sudoers) {
                'none'      { New-DeployPlanRow -Level 'ok' -Text 'sin reglas de sudo' }
                'has-rules' { New-DeployPlanRow -Level 'error' -Text "tiene reglas de sudo; quítelas (sudo -l -U $u las muestra)" }
                default     { New-DeployPlanRow -Level 'muted' -Text 'no verificable sin sudo: -Apply lo comprueba' }
            }
        }
        if ($Probe.User -eq 'exists' -and $Probe.AuthKey -eq 'present') {
            $srv['Llave'] = New-DeployPlanRow -Level 'ok' -Text 'ya autorizada'
        } else {
            $srv['Llave'] = New-DeployPlanRow -Level 'info' -Text "se agregará a authorized_keys de '$u'"
            $actions.Add("Autorizar la llave pública en ~$u/.ssh/authorized_keys (700/600)")
        }
    }

    $loc = [ordered]@{}
    switch ($Local.KeyState) {
        'present' { $loc['Llave'] = New-DeployPlanRow -Level 'ok' -Text "$($Target.KeyPath) (se reutiliza)" }
        'broken'  { $loc['Llave'] = New-DeployPlanRow -Level 'error' -Text "$($Target.KeyPath) existe sin .pub; restáurelo o bórrela" }
        default   {
            $loc['Llave'] = New-DeployPlanRow -Level 'info' -Text "$($Target.KeyPath) (se generará, ed25519 sin passphrase)"
            $actions.Insert(0, "Generar la llave $($Target.KeyPath)")
        }
    }
    switch ($Local.AliasState) {
        'match'    { $loc['Alias'] = New-DeployPlanRow -Level 'ok' -Text "$($Target.DeployAlias) ya existe y coincide" }
        'mismatch' { $loc['Alias'] = New-DeployPlanRow -Level 'error' -Text "$($Target.DeployAlias) ya existe con otros datos ($($Local.AliasDetail)); corríjalo o bórrelo en $($Target.ConfigPath)" }
        default    {
            $loc['Alias'] = New-DeployPlanRow -Level 'info' -Text "se agregará $($Target.DeployAlias) a $($Target.ConfigPath)"
            $actions.Add("Agregar 'Host $($Target.DeployAlias)' a $($Target.ConfigPath)")
        }
    }
    $actions.Add("Verificar que 'ssh $($Target.DeployAlias)' entra como '$u' y que '$u' no puede usar sudo")

    $sections = [ordered]@{
        'Destino'                = $dest
        'Estado del servidor'    = $srv
        'Estado local'           = $loc
    }
    return New-DeployPlan -Cmdlet 'New-DeployUser' -Target "$($Target.AdminAlias) ($($Target.HostName))" `
        -Sections $sections -Actions $actions.ToArray()
}

function Invoke-SshAliasScript {
    <#
    .SYNOPSIS
        Runs a bash script on a host through its ssh config alias (honours every option of the
        alias: key, port, ProxyJump...).
    .PARAMETER Capture
        Return the output lines (for read-only probes). Without it the output goes live to the
        console, which -Tty needs so an interactive sudo prompt is visible.
    .OUTPUTS
        With -Capture: [pscustomobject]@{ ExitCode; Lines }. Without it nothing is returned (the
        output is not piped, so a -tt sudo prompt renders live): the caller reads $LASTEXITCODE
        right after the call, like Invoke-RemoteBash.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Alias,
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$ScriptContent,
        [switch]$Tty,
        [switch]$Capture,
        [switch]$BatchMode,
        [string]$Prefix = 'macss_deployuser_'
    )
    # The script travels inside the ssh command, base64-encoded (no scp: one connection, and
    # the stdin stays free for the -tt sudo prompt). Scripts here are a few KB, far below the
    # command-line limits of Windows and Linux.
    $unix = $ScriptContent -replace "`r`n", "`n" -replace "`r", "`n"
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($unix))
    $remote = "/tmp/{0}{1}.sh" -f $Prefix, ([guid]::NewGuid().ToString('N'))
    $cmd = "(umask 077; printf '%s' '$b64' | base64 -d > $remote) && bash $remote; rc=`$?; rm -f $remote; exit `$rc"
    $common = @('-F', $ConfigPath)
    if ($BatchMode) { $common += @('-o', 'BatchMode=yes') }
    $ttyArgs = @(); if ($Tty) { $ttyArgs = @('-tt') }
    if ($Capture) {
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $out = & ssh @common @ttyArgs $Alias $cmd 2>&1
        $rc = $LASTEXITCODE
        $ErrorActionPreference = $prev
        return [pscustomobject]@{ ExitCode = $rc; Lines = @($out | ForEach-Object { "$_" }) }
    }
    # NOT piped on purpose (see .OUTPUTS).
    & ssh @common @ttyArgs $Alias $cmd
}
