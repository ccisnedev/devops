# StaticWebHelpers.ps1
# Publish-StaticWeb (ADR 0023): configuración, build, empaquetado y plan de un sitio estático
# cualquiera (Flutter Web, un export de Next.js, Vite, Astro...). El módulo no sabe compilar
# cada framework: ejecuta el comando que declara publish.yaml y publica la carpeta resultante.
#
# Puros (testeables sin servidor):
#   Resolve-StaticWebConfig  — publish.yaml + package.json/pubspec.yaml -> configuración validada.
#   Get-StaticWebBuildEnv    — env file -> variables que recibe el build (sin MACSS_*).
#   ConvertTo-StaticWebPlan  — sondeo + configuración -> plan común (DeployPlan.ps1).
# Con efectos locales:
#   Invoke-StaticWebBuild, New-StaticWebManifest, New-StaticWebArchive.
# Con I/O remoto:
#   Get-StaticWebPlan        — sondea el servidor (Invoke-FlutterWebProbe) y arma el plan.

# Archivo que el módulo escribe en el sitio. Declara el release completo (versión y commit) para
# que la verificación final compruebe lo que se sirve, no solo que algo responda.
$script:StaticWebManifestName = 'macss-release.json'

# Los nombres que parecen secretos se avisan en el plan: el build puede incrustarlos en el
# JavaScript publicado (en Next.js, todo NEXT_PUBLIC_*), y ahí los lee cualquiera.
$script:StaticWebSecretLikeKeyPattern = '(?i)(KEY|SECRET|PASSWORD|TOKEN)'

function Resolve-StaticWebConfig {
    <#
    .SYNOPSIS
        Lee y valida la configuración de un sitio estático.
    .DESCRIPTION
        name y version salen de package.json o, si no hay, de pubspec.yaml. publish.yaml aporta
        el puerto, el build y el modo de rutas, y puede fijar 'name' cuando el del paquete no
        sirve como nombre de directorio y de site de nginx (un paquete con scope, issue #100).
    .PARAMETER ProjectRoot
        Directorio del proyecto (donde está publish.yaml).
    .PARAMETER PublishConfig
        publish.yaml ya parseado.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)]$PublishConfig
    )

    $packageJson = Join-Path $ProjectRoot 'package.json'
    $pubspec = Join-Path $ProjectRoot 'pubspec.yaml'
    if (Test-Path -LiteralPath $packageJson -PathType Leaf) {
        $meta = Get-Content -LiteralPath $packageJson -Raw | ConvertFrom-Json
        $source = 'package.json'
    }
    elseif (Test-Path -LiteralPath $pubspec -PathType Leaf) {
        $meta = Get-Content -LiteralPath $pubspec -Raw | ConvertFrom-Yaml
        $source = 'pubspec.yaml'
    }
    else {
        throw "No se encontró package.json ni pubspec.yaml en $ProjectRoot. La versión del sitio sale de uno de los dos."
    }

    $version = "$($meta.version)".Trim()
    if (-not $version) {
        throw "$source no declara 'version'. Publish-StaticWeb identifica cada release por la versión y el commit."
    }
    $version = ($version -split '\+')[0]

    # name: publish.yaml > paquete (sin el scope '@org/').
    $declaredName = "$($PublishConfig.name)".Trim()
    $name = if ($declaredName) { $declaredName } else { ("$($meta.name)".Trim() -replace '^@[^/]+/', '') }
    if ($name -notmatch '^[a-z0-9][a-z0-9._-]*$') {
        $from = if ($declaredName) { "publish.yaml declara name: '$name'" } else { "el nombre de $source da '$name'" }
        throw "$from, que no sirve como nombre de directorio ni de site de nginx. " +
              "Declare en publish.yaml un 'name:' en minúsculas (letras, números, '.', '_' o '-')."
    }

    $port = $PublishConfig.port
    $portNum = 0
    if (-not [int]::TryParse([string]$port, [ref]$portNum) -or $portNum -lt 1 -or $portNum -gt 65535) {
        throw "publish.yaml declara 'port: $port', que no es un puerto válido. " +
              "Ponga el puerto en el que nginx sirve este sitio (1-65535)."
    }

    $build = $PublishConfig.build
    $command = if ($build) { "$($build.command)".Trim() } else { '' }
    $output = if ($build) { "$($build.output)".Trim() } else { '' }
    if (-not $command) {
        throw "publish.yaml no declara 'build.command', el comando que compila el sitio (p. ej. 'npm run build')."
    }
    if (-not $output) {
        throw "publish.yaml no declara 'build.output', la carpeta que deja el build (p. ej. 'out' o 'dist')."
    }
    $outputNorm = $output -replace '\\', '/'
    if ([System.IO.Path]::IsPathRooted($output) -or $outputNorm -match '(^|/)\.\.(/|$)' -or $outputNorm.TrimEnd('/') -in @('', '.')) {
        throw "publish.yaml declara 'build.output: $output'. Debe ser una carpeta dentro del proyecto, sin '..' y distinta de la raíz."
    }

    $routing = "$($PublishConfig.routing)".Trim()
    if (-not $routing) { $routing = 'spa' }
    if ($routing -notin @('spa', 'files')) {
        throw "publish.yaml declara 'routing: $routing'. Los valores válidos son 'spa' (toda ruta sirve index.html) y 'files' (cada ruta es un archivo .html; lo demás es 404)."
    }

    return [pscustomobject]@{
        Name          = $name
        Version       = $version
        VersionSource = $source
        Port          = $portNum
        BuildCommand  = $command
        BuildOutput   = $outputNorm.TrimEnd('/')
        Routing       = $routing
    }
}

function Get-StaticWebBuildEnv {
    <#
    .SYNOPSIS
        Variables del env file que recibe el build, sin las MACSS_* (son del despliegue).
    .DESCRIPTION
        Muchos frameworks fijan la configuración al compilar (NEXT_PUBLIC_*, VITE_*): la URL de
        la API de UAT y la de producción dan sitios distintos. Por eso el build recibe las
        variables del mismo env file que elige el destino. Solo los NOMBRES llegan al plan,
        porque el plan se guarda en disco.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $vars = [ordered]@{}
    $all = (Read-DotEnv -Path $Path).Env
    foreach ($key in ($all.Keys | Where-Object { $_ -notlike 'MACSS_*' } | Sort-Object)) {
        $vars[$key] = $all[$key]
    }
    return [pscustomobject]@{
        Path           = $Path
        Vars           = $vars
        SecretLikeKeys = [string[]]@($vars.Keys | Where-Object { $_ -match $script:StaticWebSecretLikeKeyPattern })
    }
}

function Invoke-StaticWebBuild {
    <#
    .SYNOPSIS
        Ejecuta build.command en el proyecto, con las variables del env file en el entorno.
    .DESCRIPTION
        Corre en un pwsh hijo: el comando de publish.yaml no ve las variables ni la ubicación de
        esta sesión, y las variables del env file no quedan en ella después.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$Command,
        $BuildEnv
    )

    $saved = @{}
    if ($BuildEnv) {
        foreach ($key in $BuildEnv.Vars.Keys) {
            $saved[$key] = [Environment]::GetEnvironmentVariable($key)
            [Environment]::SetEnvironmentVariable($key, [string]$BuildEnv.Vars[$key])
        }
    }
    $pwsh = (Get-Process -Id $PID).Path
    Push-Location -LiteralPath $ProjectRoot
    try {
        & $pwsh -NoProfile -NonInteractive -Command $Command
        $code = $LASTEXITCODE
    }
    finally {
        Pop-Location
        foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
    }
    if ($code -ne 0) {
        throw "El build falló (código $code): $Command"
    }
}

function New-StaticWebManifest {
    <#
    .SYNOPSIS
        Escribe macss-release.json en la salida del build.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OutputPath,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$ReleaseId
    )

    $manifest = [ordered]@{ name = $Name; version = $Version; release = $ReleaseId } | ConvertTo-Json -Compress
    $path = Join-Path $OutputPath $script:StaticWebManifestName
    [IO.File]::WriteAllText($path, $manifest + "`n", [Text.UTF8Encoding]::new($false))
    return $path
}

function New-StaticWebArchive {
    <#
    .SYNOPSIS
        Empaqueta la salida del build como tar.gz, con los archivos en la raíz.
    .DESCRIPTION
        tar y no zip: el tar de Windows (bsdtar) guarda las rutas con '/', y el servidor lo abre
        con el tar de siempre. Compress-Archive escribía '\' y unzip avisaba en cada despliegue.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OutputPath,
        [Parameter(Mandatory)][string]$Destination
    )

    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Force }
    & tar -czf $Destination -C $OutputPath .
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $Destination)) {
        throw "No se pudo empaquetar $OutputPath (tar terminó con código $LASTEXITCODE)."
    }
}

function ConvertTo-StaticWebPlan {
    <#
    .SYNOPSIS
        Puro: sondeo + configuración -> plan común (ADR 0009).
    .DESCRIPTION
        Las filas del servidor siguen el mismo criterio que Publish-FlutterWeb: un site de nginx
        que no sirve desde <webroot>/<name>/current o un puerto ocupado son 'error', y -Apply los
        convierte en un alto antes de compilar.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Probe,
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Identity,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$IP,
        [Parameter(Mandatory)][string]$RemoteWebRoot,
        $BuildEnv
    )

    $release = $Identity.ReleaseId
    $name = $Config.Name
    $port = $Config.Port

    $currentRow = if ($Probe.Current -eq 'none') {
        New-DeployPlanRow -Text '(primer deploy)' -Level 'warn'
    } elseif ($Probe.Current -eq $release) {
        New-DeployPlanRow -Text "$($Probe.Current) (es el mismo release)" -Level 'warn'
    } else {
        New-DeployPlanRow -Text $Probe.Current -Level 'info'
    }

    $releaseRow = if ($Probe.Release -eq 'exists') {
        New-DeployPlanRow -Text "$release ya existe (se reemplazará)" -Level 'warn'
    } else {
        New-DeployPlanRow -Text "$release (nueva)" -Level 'ok'
    }

    $nginxRow = switch ($Probe.Nginx) {
        'exists'        { New-DeployPlanRow -Text 'config existe (no se modifica)' -Level 'info' }
        'root-mismatch' { New-DeployPlanRow -Level 'error' -Text "el site no sirve desde '$RemoteWebRoot/$name/current' — mover el symlink no cambiaría lo que se ve" }
        'port-in-use'   { New-DeployPlanRow -Text "PUERTO $port EN USO — el deploy fallará" -Level 'error' }
        'will-create'   { New-DeployPlanRow -Text "se creará config en puerto $port (rutas: $($Config.Routing))" -Level 'ok' }
        default         { New-DeployPlanRow -Text "estado desconocido ($($Probe.Nginx))" -Level 'warn' }
    }

    # Instalar no usa sudo (ADR 0023 §7): la carpeta del sitio debe ser del usuario de despliegue.
    # Si no lo es, el plan lo dice como bloqueante con el comando de la preparación única.
    $appDir = "$RemoteWebRoot/$name"
    $who = if ($Probe.PSObject.Properties['DeployUser'] -and $Probe.DeployUser) { $Probe.DeployUser } else { 'el usuario de despliegue' }
    $owner = if ($Probe.PSObject.Properties['DeployGroup'] -and $Probe.DeployGroup) { "`"$($Probe.DeployUser):$($Probe.DeployGroup)`"" } else { '<usuario>:<grupo>' }
    $webDir = if ($Probe.PSObject.Properties['WebDir']) { $Probe.WebDir } else { 'desconocido' }
    $dirRow = switch ($webDir) {
        'writable'     { New-DeployPlanRow -Level 'ok' -Text "$appDir es escribible por $who" }
        'creatable'    { New-DeployPlanRow -Level 'ok' -Text "$appDir se creará ($RemoteWebRoot es escribible por $who)" }
        'not-writable' { New-DeployPlanRow -Level 'error' -Text "$appDir no es escribible por $who. Preparación única (un administrador): sudo chown -R $owner $appDir" }
        'missing'      {
            $o = if ($Probe.DeployGroup) { "-o `"$($Probe.DeployUser)`" -g `"$($Probe.DeployGroup)`"" } else { '-o <usuario> -g <grupo>' }
            New-DeployPlanRow -Level 'error' -Text "$appDir no existe y $who no puede crearlo. Preparación única (un administrador): sudo install -d $o -m 755 $appDir"
        }
        default        { New-DeployPlanRow -Level 'warn' -Text "no se pudo comprobar si $who puede escribir en $appDir" }
    }

    # Crear un site de nginx sí requiere root, y solo pasa la primera vez. Sin sudo, es un bloqueante.
    $sudo = if ($Probe.PSObject.Properties['Sudo']) { $Probe.Sudo } else { 'desconocido' }
    if ($Probe.Nginx -eq 'will-create' -and $sudo -eq 'no') {
        $nginxRow = New-DeployPlanRow -Level 'error' -Text ("el site no existe y crearlo requiere sudo, que $who no tiene. " +
            "Preparación única (un administrador): crear /etc/nginx/sites-available/$name con 'listen $port;' y 'root $appDir/current;', habilitarlo y recargar nginx")
    }

    $portRow = $null
    $probePorts = @()
    if ($Probe.PSObject.Properties['NginxPorts']) { $probePorts = @($Probe.NginxPorts) }
    if ($probePorts.Count -gt 0) {
        $portRow = if ($probePorts -contains [int]$port) {
            New-DeployPlanRow -Level 'info' -Text "$port (coincide con el site)"
        } else {
            New-DeployPlanRow -Level 'warn' -Text "publish.yaml declara $port, pero el site escucha en $($probePorts -join ', '); la verificación final mira $port"
        }
    }

    $treeRow = if (-not $Identity.InGitRepo) {
        New-DeployPlanRow -Level 'warn' -Text 'sin repositorio git: el release no lleva commit'
    } elseif ($Identity.Dirty) {
        New-DeployPlanRow -Level 'warn' -Text 'cambios sin commitear: -Apply falla salvo -AllowDirty'
    } else {
        New-DeployPlanRow -Level 'ok' -Text 'limpio'
    }

    $envRow = if (-not $BuildEnv) {
        New-DeployPlanRow -Level 'muted' -Text 'ninguna (sin env file)'
    } else {
        $file = Split-Path -Leaf $BuildEnv.Path
        $keys = @($BuildEnv.Vars.Keys)
        $text = if ($keys.Count) { "$($keys -join ', ') (de $file)" } else { "ninguna ($file solo trae claves MACSS_*)" }
        $secretLike = @($BuildEnv.SecretLikeKeys)
        if ($secretLike.Count) {
            New-DeployPlanRow -Level 'warn' -Text "$text; si el build las incrusta, quedan publicadas: $($secretLike -join ', ')"
        } else {
            New-DeployPlanRow -Level 'info' -Text $text
        }
    }

    $actions = @(
        "Compilar en local: $($Config.BuildCommand)",
        "Escribir $script:StaticWebManifestName en $($Config.BuildOutput)/",
        "Empaquetar $($Config.BuildOutput)/ en tar.gz y subirlo a ${IP}:/tmp/",
        "Instalar en $RemoteWebRoot/$name/releases/$release/",
        "Actualizar symlink current → $release"
    )
    if ($Probe.Nginx -notin @('exists', 'root-mismatch')) {
        $actions += "Crear configuración nginx en puerto $port (rutas: $($Config.Routing))"
    }
    $actions += "Verificar que el puerto $port sirve $release"

    $sections = [ordered]@{
        'Configuración local' = [ordered]@{
            'Proyecto'  = "$name (versión de $($Config.VersionSource))"
            'Release'   = $release
            'Servidor'  = "$Server ($IP)"
            'Puerto'    = "$port"
            'Build'     = "$($Config.BuildCommand) → $($Config.BuildOutput)/"
            'Árbol git' = $treeRow
            'Variables' = $envRow
        }
        'Estado del servidor' = [ordered]@{
            'Carpeta' = $dirRow
            'Current' = $currentRow
            'Release' = $releaseRow
            'Nginx'   = $nginxRow
            'Puerto'  = $portRow
        }
    }

    return New-DeployPlan -Cmdlet 'Publish-StaticWeb' -Target "$Server ($IP)" -Sections $sections -Actions $actions
}

function Get-StaticWebPlan {
    <#
    .SYNOPSIS
        Sondea el servidor y arma el plan. Lo llaman -Plan y -Apply, así muestran el mismo plan.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Identity,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$User,
        [Parameter(Mandatory)][string]$IP,
        [Parameter(Mandatory)][int]$SshPort,
        [Parameter(Mandatory)][string]$PrivateKeyPath,
        [Parameter(Mandatory)][string]$RemoteWebRoot,
        $BuildEnv
    )

    # El sondeo de Publish-FlutterWeb ya es genérico (current, release, site de nginx, puerto).
    $probe = Invoke-FlutterWebProbe -AppName $Config.Name -Release $Identity.ReleaseId -User $User -IP $IP `
        -SshPort $SshPort -PrivateKeyPath $PrivateKeyPath -Port $Config.Port -RemoteWebRoot $RemoteWebRoot

    return ConvertTo-StaticWebPlan -Probe $probe -Config $Config -Identity $Identity -Server $Server `
        -IP $IP -RemoteWebRoot $RemoteWebRoot -BuildEnv $BuildEnv
}


function Invoke-StaticWebReleaseCommand {
    <#
    .SYNOPSIS
    -ShowReleases y -RollbackTo de Publish-StaticWeb (ADR 0026).
    .DESCRIPTION
    No compila ni mira el árbol git: el release destino ya está en el servidor.
    -RollbackTo sin -Apply solo muestra el plan. Con -Apply: valida, mueve 'current', verifica lo
    que sirve nginx y, si la verificación falla, vuelve al release en que estaba.
    .PARAMETER Mode
    ShowReleases | RollbackPlan | RollbackApply (el parameter set del cmdlet).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('ShowReleases', 'RollbackPlan', 'RollbackApply')][string]$Mode,
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$EnvFile,
        [Parameter(Mandatory)][string]$ProjectRoot,
        [string]$RollbackTo = '',
        [switch]$AutoApprove
    )

    $cmdlet = 'Publish-StaticWeb'
    $manifest = $script:StaticWebManifestName
    $remoteWebRoot = '/var/www'
    $ssh = Read-SSHConfig -HostAlias $Server
    $sshArgs = @{ User = $ssh.User; IP = $ssh.HostName; Port = $ssh.Port; KeyPath = $ssh.IdentityFile }

    $listScript = Get-ReleaseScript -ScriptName 'List-StaticWebReleases.sh' -Placeholders @{
        '__NAME__'     = $Config.Name
        '__WEB_ROOT__' = $remoteWebRoot
        '__MANIFEST__' = $manifest
    }
    $lines = Invoke-RemoteScriptCapture -ScriptContent $listScript @sshArgs -ScriptPrefix 'psdevops_list_staticweb_'
    $list = ConvertFrom-ReleaseListOutput -Lines $lines

    if ($Mode -eq 'ShowReleases') {
        if (-not $list.Reachable) {
            throw "El servidor '$Server' no respondió al sondeo de releases:`n  $((@($lines) | Select-Object -Last 5) -join "`n  ")"
        }
        Show-ReleaseList -Lines (Get-ReleaseListLines -List $list -Cmdlet $cmdlet -Name $Config.Name -Server $Server -EnvFile $EnvFile)
        return
    }

    $notes = @{
        'Pestañas' = (New-DeployPlanRow 'las pestañas abiertas siguen con la versión que cargaron hasta que recargan, igual que después de un despliegue' 'muted')
    }
    $actions = @("Verificar que el puerto $($Config.Port) sirve el release destino (lee $manifest)")
    $rollbackPlan = ConvertTo-RollbackPlan -List $list -RollbackTo $RollbackTo -Cmdlet $cmdlet `
        -Server $Server -IP $ssh.HostName -Actions $actions -Notes $notes

    if ($Mode -eq 'RollbackPlan') {
        Write-Host "  Modo: SOLO REPORTE (no se realizarán cambios)" -ForegroundColor Yellow
        Show-DeployPlan -Plan $rollbackPlan
        if (-not $rollbackPlan.NoOp -and @(Get-DeployPlanBlocker -Plan $rollbackPlan).Count -eq 0) {
            Write-Host "  Para hacerlo: $cmdlet -EnvFile $EnvFile -RollbackTo $RollbackTo -Apply" -ForegroundColor Cyan
        }
        $reportPath = Save-DeployPlan -Plan $rollbackPlan -ProjectRoot $ProjectRoot
        Write-Host "  Reporte del plan: $reportPath" -ForegroundColor DarkGray
        Write-Host ""
        return
    }

    Show-DeployPlan -Plan $rollbackPlan
    $blockers = @(Get-DeployPlanBlocker -Plan $rollbackPlan)
    if ($blockers.Count -gt 0) {
        throw ("No se puede volver atrás: $($blockers.Count) problema(s):`n  - " + ($blockers -join "`n  - "))
    }
    $from = $rollbackPlan.From
    $target = $rollbackPlan.RollbackTarget
    if ($rollbackPlan.NoOp) {
        Write-Host "  $target ya es el release activo: no hay nada que hacer." -ForegroundColor Green
        Write-Host ""
        return [pscustomobject]@{ From = $from; To = $target; Changed = $false; Verified = $true }
    }

    if (-not (Confirm-MacssChange -Action "Volver $($Config.Name) de $from a $target en '$Server'" -AutoApprove:$AutoApprove)) {
        Write-Host "  Rollback cancelado." -ForegroundColor Yellow
        return
    }

    $actor = Get-MacssActor
    $switch = {
        param([string]$To, [string]$Expected, [string]$Action)
        $s = Get-ReleaseScript -ScriptName 'Switch-StaticWebRelease.sh' -Placeholders @{
            '__NAME__'             = $Config.Name
            '__WEB_ROOT__'         = $remoteWebRoot
            '__MANIFEST__'         = $manifest
            '__TARGET__'           = $To
            '__EXPECTED_CURRENT__' = $Expected
            '__ACTION__'           = $Action
            '__ACTOR__'            = $actor
        }
        Invoke-RemoteScript -ScriptContent $s @sshArgs -ScriptPrefix 'psdevops_switch_staticweb_'
    }

    Write-Host "  Moviendo 'current' a $target..." -ForegroundColor Cyan
    $exitCode = & $switch $target $from 'rollback'
    if ($exitCode -ne 0) {
        $why = switch ($exitCode) {
            3  { "'current' cambió desde el plan; repita -Plan" }
            4  { 'el release destino no existe o está incompleto' }
            75 { 'otra operación (despliegue o rollback) está en curso' }
            default { "el script terminó con código $exitCode" }
        }
        throw "No se movió 'current' ($why). El sitio sigue sirviendo $from."
    }

    $info = $list.Releases | Where-Object { $_.Release -ceq $target } | Select-Object -First 1
    $version = if ($info.Version) { $info.Version } elseif ($target -match '^v(.+?)\+') { $Matches[1] } else { $target }

    Write-Host "  Verificando lo que se sirve..." -ForegroundColor Cyan
    $check = Invoke-WebVerification -Port $Config.Port -ExpectedVersion $version -ExpectedRelease $target `
        -VersionPath $manifest -User $ssh.User -IP $ssh.HostName -SshPort $ssh.Port -KeyPath $ssh.IdentityFile
    if ($check.Level -in 'ok', 'warn') {
        $color = if ($check.Level -eq 'ok') { 'Green' } else { 'Yellow' }
        Write-Host "  $(if ($check.Level -eq 'ok') { 'OK' } else { 'AVISO' }): $($check.Text)" -ForegroundColor $color
        Write-Host ""
        Write-Host "  Vuelto a: $($Config.Name) $target (antes: $from)" -ForegroundColor Green
        Write-Host "  Para deshacerlo: $cmdlet -EnvFile $EnvFile -RollbackTo previous -Plan" -ForegroundColor DarkGray
        Write-Host ""
        return [pscustomobject]@{ From = $from; To = $target; Changed = $true; Verified = $true }
    }

    Write-Host "  FALLO: $($check.Text)" -ForegroundColor Red
    Write-Host "  Volviendo a $from..." -ForegroundColor Yellow
    $revertCode = & $switch $from $target 'revert'
    if ($revertCode -ne 0) {
        $appDir = "$remoteWebRoot/$($Config.Name)"
        throw ("El rollback a $target no verificó ($($check.Text)) y la vuelta a $from también falló (código $revertCode). " +
               "'current' puede estar en $target. Para dejarlo en $from a mano: " +
               "ssh $Server 'ln -sfn $appDir/releases/$from $appDir/current.tmp && mv -T $appDir/current.tmp $appDir/current'")
    }
    throw "El rollback a $target no verificó ($($check.Text)). Se volvió a $from, que es lo que se sirve ahora."
}
