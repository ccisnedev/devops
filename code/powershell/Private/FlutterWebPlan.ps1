# FlutterWebPlan.ps1
# Builds the Publish-FlutterWeb deploy plan (local config + live server state + actions) as a
# common plan object (DeployPlan.ps1). Shared by -Plan and -Apply so both render the same plan
# (ADR 0002 §"Confirmation flow" step 1, ADR 0009). The remote probe is read-only.
#
# Split in three so the decision logic is testable without a server:
#   Invoke-FlutterWebProbe   — I/O only: SSH to the server, return the three raw states.
#   ConvertTo-FlutterWebPlan — pure: raw states + local config -> plan object (severities/actions).
#   Get-FlutterWebPlan       — composition of the two; what the cmdlet calls.

function Invoke-FlutterWebProbe {
    <#
    .SYNOPSIS
        Read-only remote probe. Returns the raw server states as an object.
    .DESCRIPTION
        Queries the `current` symlink, whether the target release directory already exists, and
        the nginx site status (exists / port-in-use / will-create). Never mutates the server.
        Unparseable output leaves a field as 'desconocido' rather than guessing.
    .OUTPUTS
        [pscustomobject] with Current, Release and Nginx (all strings).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AppName,
        [Parameter(Mandatory)][string]$Release,
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][string]$IP,
        [Parameter(Mandatory)][int]$SshPort,
        [Parameter(Mandatory)][string]$PrivateKeyPath,
        [Parameter(Mandatory)]$Port,
        [Parameter(Mandatory)][string]$RemoteWebRoot
    )

    $reportScript = @"
#!/bin/bash
# Versión actual (symlink current)
if [ -L "$RemoteWebRoot/$AppName/current" ]; then
    CURRENT=`$(readlink "$RemoteWebRoot/$AppName/current" | xargs basename)
    echo "CURRENT:`$CURRENT"
else
    echo "CURRENT:none"
fi

# Release destino ya existe?
if [ -d "$RemoteWebRoot/$AppName/releases/$Release" ]; then
    echo "RELEASE:exists"
else
    echo "RELEASE:new"
fi

# Nginx config. No basta con que exista: si el site no sirve desde <webroot>/<app>/current,
# mover el symlink no cambia nada de cara al usuario y el deploy seria un exito falso.
SITE="/etc/nginx/sites-available/$AppName"
if [ -f "`$SITE" ]; then
    # El site y los archivos que incluye (un nivel): el root o el listen pueden estar en un snippet
    # compartido. Una ruta relativa de include es relativa a /etc/nginx; los globs se expanden.
    FILES="`$SITE"
    for inc in `$(grep -Eho "^[^#]*include[[:space:]]+[^;]+;" "`$SITE" | sed -E "s/^[^#]*include[[:space:]]+//; s/[[:space:]]*;.*`$//"); do
        case "`$inc" in /*) ;; *) inc="/etc/nginx/`$inc" ;; esac
        for f in `$inc; do [ -f "`$f" ] && FILES="`$FILES `$f"; done
    done
    if cat `$FILES 2>/dev/null | grep -Eq "^[^#]*root[[:space:]]+$RemoteWebRoot/$AppName/current/?[[:space:]]*;"; then
        echo "NGINX:exists"
    else
        echo "NGINX:root-mismatch"
    fi
    # Puertos que declara el site, para contrastarlos con el de publish.yaml. listen acepta
    # "3102", "127.0.0.1:3102" o "[::]:3102": se toma el número final.
    PORTS=`$(cat `$FILES 2>/dev/null | grep -Eo "^[^#]*listen[[:space:]]+[^[:space:];]+" | grep -Eo "[0-9]+`$" | sort -un | paste -sd, -)
    [ -n "`$PORTS" ] && echo "NGINXPORTS:`$PORTS"
else
    if ss -tlnH sport = :$Port | grep -q .; then
        echo "NGINX:port-in-use"
    else
        echo "NGINX:will-create"
    fi
fi

# Quién despliega y qué puede hacer sin root. Publish-StaticWeb no usa sudo para instalar: la
# carpeta del sitio debe ser del usuario de despliegue (ADR 0023 §7).
echo "DEPLOYUSER:`$(id -un):`$(id -gn)"
if [ -d "$RemoteWebRoot/$AppName" ]; then
    if [ -w "$RemoteWebRoot/$AppName" ]; then echo "WEBDIR:writable"; else echo "WEBDIR:not-writable"; fi
elif [ -w "$RemoteWebRoot" ]; then
    echo "WEBDIR:creatable"
else
    echo "WEBDIR:missing"
fi
if sudo -n true 2>/dev/null; then echo "SUDO:yes"; else echo "SUDO:no"; fi
"@

    $tmpLocal = New-UnixTempFile -Content $reportScript -Prefix "psdevops_report_flutterweb_"
    try {
        $remoteName = [IO.Path]::GetFileName($tmpLocal)
        $remotePath = "/tmp/$remoteName"

        Invoke-RemoteCopy -LocalPath $tmpLocal -RemotePath $remotePath `
                          -User $User -IP $IP -Port $SshPort -KeyPath $PrivateKeyPath `
                          -Descripcion 'el sondeo del plan'

        $remoteCmd = "bash $remotePath ; rc=`$?; rm -f $remotePath; exit `$rc"
        $output = & ssh -i $PrivateKeyPath -p $SshPort "$($User)@$($IP)" $remoteCmd 2>&1
    }
    finally {
        Remove-Item -LiteralPath $tmpLocal -ErrorAction SilentlyContinue
    }

    $probe = [pscustomobject]@{
        Current = 'desconocido'
        Release = 'desconocido'
        Nginx      = 'desconocido'
        NginxPorts = @()
        WebDir     = 'desconocido'
        Sudo       = 'desconocido'
        DeployUser = ''
        DeployGroup = ''
    }
    foreach ($line in $output) {
        if ($line -match '^CURRENT:(.+)$') { $probe.Current = $Matches[1] }
        if ($line -match '^RELEASE:(.+)$') { $probe.Release = $Matches[1] }
        if ($line -match '^NGINX:(.+)$')      { $probe.Nginx = $Matches[1] }
        if ($line -match '^NGINXPORTS:(.+)$') { $probe.NginxPorts = @($Matches[1] -split ',' | ForEach-Object { [int]$_ }) }
        if ($line -match '^WEBDIR:(.+)$')     { $probe.WebDir = $Matches[1] }
        if ($line -match '^SUDO:(.+)$')       { $probe.Sudo = $Matches[1] }
        if ($line -match '^DEPLOYUSER:([^:]+):(.+)$') { $probe.DeployUser = $Matches[1]; $probe.DeployGroup = $Matches[2] }
    }
    return $probe
}

function ConvertTo-FlutterWebPlan {
    <#
    .SYNOPSIS
        Pure: turns the raw probe states plus local config into the common plan object.
    .DESCRIPTION
        No I/O — this is where severity is decided, so it is unit-testable without a server.
        'port-in-use' and a broken .env.example contract are the 'error' levels: the apply is
        known to fail (or to deploy a broken app), which Get-DeployPlanBlocker turns into a
        hard stop in -Apply.
    .PARAMETER Probe
        Object from Invoke-FlutterWebProbe (Current/Release/Nginx).
    .PARAMETER BuildEnv
        Object from Get-FlutterBuildEnv, or $null when the build runs without an env file
        (ADR 0018). Only the key NAMES reach the plan: the plan is persisted to disk.
    .PARAMETER ContractProblems
        Output of Test-FlutterEnvContract (ADR 0018 §8). Any problem turns the Dart-defines row
        into 'error': the build would compile with empty dart-defines and the deploy would go
        green, so -Apply must stop before building.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Probe,
        [Parameter(Mandatory)][string]$AppName,
        [Parameter(Mandatory)][string]$Release,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$IP,
        [Parameter(Mandatory)]$Port,
        [Parameter(Mandatory)][string]$RemoteWebRoot,
        $BuildEnv,
        [string[]]$ContractProblems = @()
    )

    # ─── Server-state rows (with severity levels) ────────
    if ($Probe.Current -eq 'none') {
        $currentRow = New-DeployPlanRow -Text '(primer deploy)' -Level 'warn'
    }
    else {
        $currentRow = New-DeployPlanRow -Text $Probe.Current -Level 'info'
    }

    if ($Probe.Release -eq 'exists') {
        $releaseRow = New-DeployPlanRow -Text "$Release ya existe (se sobreescribirá)" -Level 'warn'
    }
    else {
        $releaseRow = New-DeployPlanRow -Text "$Release (nueva)" -Level 'ok'
    }

    if ($Probe.Nginx -eq 'exists') {
        $nginxRow = New-DeployPlanRow -Text 'config existe (no se modifica)' -Level 'info'
    }
    elseif ($Probe.Nginx -eq 'root-mismatch') {
        $nginxRow = New-DeployPlanRow -Level 'error' `
            -Text "el site no sirve desde '$RemoteWebRoot/$AppName/current' — mover el symlink no cambiaria lo que se ve"
    }
    elseif ($Probe.Nginx -eq 'port-in-use') {
        $nginxRow = New-DeployPlanRow -Text "PUERTO $Port EN USO — el deploy fallará" -Level 'error'
    }
    else {
        $nginxRow = New-DeployPlanRow -Text "se creará config en puerto $Port" -Level 'ok'
    }

    # El puerto declarado en publish.yaml no modifica un site existente, pero sigue usandose para
    # la verificacion final por HTTP: si no coincide, el reporte comprueba algo que no es el sitio.
    $probePorts = @()
    if ($Probe.PSObject.Properties['NginxPorts']) { $probePorts = @($Probe.NginxPorts) }

    $portRow = $null
    if ($probePorts.Count -gt 0) {
        if ($probePorts -contains [int]$Port) {
            $portRow = New-DeployPlanRow -Level 'info' -Text "$Port (coincide con el site)"
        } else {
            $portRow = New-DeployPlanRow -Level 'warn' `
                -Text "publish.yaml declara $Port, pero el site escucha en $($probePorts -join ', ')"
        }
    }

    # ─── Actions -Apply will perform ─────────────────────
    # ─── Dart-defines (ADR 0018) ─────────────────────────
    $buildCmd = 'Invoke-FlutterBuild -Web'
    if ($BuildEnv) {
        $buildCmd += " -EnvFile $(Split-Path -Leaf $BuildEnv.Path)"
        $defineText = if ($BuildEnv.Defines.Count) {
            "$($BuildEnv.Defines.Keys -join ', ') (de $(Split-Path -Leaf $BuildEnv.Path))"
        } else {
            "ninguno ($(Split-Path -Leaf $BuildEnv.Path) solo trae claves MACSS_*)"
        }
        $secretLike = @($BuildEnv.SecretLikeKeys)
        $definesRow = if ($secretLike.Count) {
            New-DeployPlanRow -Level 'warn' -Text ("$defineText; parecen secretos y quedan en el " +
                "JavaScript publicado: $($secretLike -join ', ')")
        } else {
            New-DeployPlanRow -Level 'info' -Text $defineText
        }
    } else {
        $definesRow = New-DeployPlanRow -Level 'muted' -Text 'ninguno (sin env file)'
    }

    $actions = @(
        "Compilar Flutter Web ($buildCmd)",
        'Comprimir artefactos en zip',
        "Subir zip a ${IP}:/tmp/",
        "Instalar en ${RemoteWebRoot}/${AppName}/releases/${Release}/",
        "Actualizar symlink current → $Release"
    )
    # 'root-mismatch' significa que el site YA existe y apunta a otro sitio: no hay nada que
    # crear, hay que corregirlo a mano. Anunciar una creacion aqui seria describir mal el plan.
    if ($Probe.Nginx -notin @('exists', 'root-mismatch')) {
        $actions += "Crear configuración nginx en puerto $Port"
    }

    # ─── Contrato .env.example (ADR 0018 §8) ─────────────
    $contract = @($ContractProblems | Where-Object { $_ })
    if ($contract.Count) {
        $definesRow = New-DeployPlanRow -Level 'error' -Text ($contract -join ' ')
    }

    $sections = [ordered]@{
        'Configuración local' = [ordered]@{
            'Proyecto' = $AppName
            'Versión'  = $Release
            'Servidor' = "$Server ($IP)"
            'Puerto'   = "$Port"
            'Dart-defines' = $definesRow
        }
        'Estado del servidor' = [ordered]@{
            'Current' = $currentRow
            'Release' = $releaseRow
            'Nginx'   = $nginxRow
            'Puerto'  = $portRow
        }
    }

    return New-DeployPlan -Cmdlet 'Publish-FlutterWeb' -Target "$Server ($IP)" `
        -Sections $sections -Actions $actions
}

function Get-FlutterWebPlan {
    <#
    .SYNOPSIS
        Probes the server and returns the Publish-FlutterWeb plan object.
    .DESCRIPTION
        Composition of Invoke-FlutterWebProbe (I/O) and ConvertTo-FlutterWebPlan (pure).
        Called by BOTH -Plan and -Apply so the two render the same plan by construction.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$AppName,
        [Parameter(Mandatory)][string]$Release,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][string]$IP,
        [Parameter(Mandatory)][int]$SshPort,
        [Parameter(Mandatory)][string]$PrivateKeyPath,
        [Parameter(Mandatory)]$Port,
        [Parameter(Mandatory)][string]$RemoteWebRoot,
        $BuildEnv,
        [string[]]$ContractProblems = @()
    )

    $probe = Invoke-FlutterWebProbe -AppName $AppName -Release $Release -User $User -IP $IP `
        -SshPort $SshPort -PrivateKeyPath $PrivateKeyPath -Port $Port -RemoteWebRoot $RemoteWebRoot

    return ConvertTo-FlutterWebPlan -Probe $probe -AppName $AppName -Release $Release `
        -Server $Server -IP $IP -Port $Port -RemoteWebRoot $RemoteWebRoot -BuildEnv $BuildEnv `
        -ContractProblems $ContractProblems
}
