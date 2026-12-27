# NodeApiReleases.ps1
# -ShowReleases y -RollbackTo de Publish-NodeApi (ADR 0026, ADR 0027), y las dos piezas que el
# rollback comparte con el despliegue: el script que (re)arranca el proceso y el healthcheck.
#
# El flujo es el común (Invoke-ReleaseCommand). Lo propio de una API Node:
#   - completo = RELEASE declara el release y está el entrypoint de publish.yaml
#     (ReleaseCheck-NodeApi.sh);
#   - el plan compara el .env (solo nombres de claves) y el puerto del release activo con los
#     del destino, y dice lo que no vuelve atrás: la base de datos, shared/ y la versión de Node;
#   - después de mover 'current' se reinicia por el mismo camino del despliegue
#     (Manage-NodeProcess.sh), se hace el healthcheck en el puerto del destino y se comprueba
#     que los procesos vivos corren desde releases/<destino>: su directorio, su script y las
#     opciones y argumentos con que arrancaron (Test-NodeProcessRelease.sh).

function Resolve-NodeApiReleaseConfig {
    <#
    .SYNOPSIS
    Lo que -ShowReleases y -RollbackTo necesitan de package.json y publish.yaml.
    .DESCRIPTION
    Mismos valores por defecto que -Apply. No lee el env file ni mira git: el destino ya está en el
    servidor, y su configuración es la que viaja con él.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ProjectRoot)

    $configResolution = Resolve-PublishConfigPath -ProjectRoot $ProjectRoot
    if (-not $configResolution.Path) {
        throw "No se encontró publish.yaml. Ejecute 'Publish-NodeApi -Init' primero."
    }
    if ($configResolution.IsLegacy) {
        Deny-DeprecatedUsage -Cmdlet 'Publish-NodeApi' -What 'deploy.yaml' `
            -UseInstead 'publish.yaml' -Since '6.0.0' `
            -Detail "Renombre el archivo: el contenido no cambia." -Reference 'ADR 0012'
    }
    $packageJsonPath = Join-Path $ProjectRoot 'package.json'
    if (-not (Test-Path $packageJsonPath)) { throw "No se encontró package.json en $ProjectRoot." }

    $pkg = Get-Content $packageJsonPath -Raw | ConvertFrom-Json
    $deployConfig = Get-Content $configResolution.Path -Raw | ConvertFrom-Yaml
    $runtime = Resolve-NodeRuntime -PublishConfig $deployConfig
    $rt = $deployConfig.runtime

    $processManager = if ($rt -and $rt.processManager) { "$($rt.processManager)" } else { 'systemd' }
    if ($processManager -notin @('systemd', 'pm2')) {
        throw "Process manager '$processManager' no soportado. Use 'systemd' o 'pm2'."
    }

    return [pscustomobject]@{
        Name           = $pkg.name
        Entrypoint     = $runtime.Entrypoint
        SharedPaths    = @($runtime.SharedPaths)
        ProcessManager = $processManager
        UseSudo        = [bool]($rt -and ($null -ne $rt.useSudo) -and [bool]$rt.useSudo)
        HealthRetries  = if ($deployConfig.health -and $deployConfig.health.retries) { [int]$deployConfig.health.retries } else { 6 }
        HealthInterval = if ($deployConfig.health -and $deployConfig.health.interval) { [int]$deployConfig.health.interval } else { 3 }
        BasePath       = Resolve-ApiBasePath -PackageJson $pkg -PublishConfig $deployConfig
    }
}

function New-NodeProcessScript {
    <#
    .SYNOPSIS
    Manage-NodeProcess.sh con los placeholders del despliegue: el proceso arranca desde 'current'.
    .DESCRIPTION
    Lo usan el despliegue y el rollback. Que sea el mismo es la garantía contra la trampa de pm2:
    con delete + start desde 'current' + save, pm2 no se queda con la ruta resuelta de un release
    anterior (#110).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$AppDir,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ProcessManager,
        [Parameter(Mandatory)][string]$Entrypoint,
        [Parameter(Mandatory)][string]$Port,
        [Parameter(Mandatory)][string]$User
    )

    $current = "$AppDir/current"
    return Get-BashScript -ScriptName 'Manage-NodeProcess.sh' -Placeholders @{
        '__NAME__'            = $Name
        '__PROCESS_MANAGER__' = $ProcessManager
        '__ENTRY_PATH__'      = "$current/$Entrypoint"
        '__WORKING_DIR__'     = $current
        '__ENV_FILE__'        = "$current/.env"
        '__PORT__'            = $Port
        '__USER__'            = $User
    }
}

function New-NodeHealthcheck {
    <#
    .SYNOPSIS
    La URL del healthcheck de una API y el Healthcheck.sh que la sondea con health.retries/interval.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Port,
        [AllowEmptyString()][string]$BasePath = '',
        [int]$Retries = 6,
        [int]$Interval = 3
    )

    $url = "http://127.0.0.1:$Port$BasePath/health"
    $script = Get-BashScript -ScriptName 'Healthcheck.sh' -Placeholders @{
        '__HEALTHURL__' = $url
        '__RETRIES__'   = "$Retries"
        '__INTERVAL__'  = "$Interval"
    }
    return [pscustomobject]@{ Url = $url; Script = $script; Retries = $Retries; Interval = $Interval }
}

function Get-NodeApiRollbackDetails {
    <#
    .SYNOPSIS
    Puro: las filas y los pasos que el plan de un rollback de Publish-NodeApi agrega a los comunes.
    .DESCRIPTION
    Compara el release activo con el destino a partir de las líneas DETAIL del sondeo
    (ReleaseCheck-NodeApi.sh): de dónde sale la configuración, los NOMBRES de las claves del .env
    y el puerto. Un puerto que no se puede determinar bloquea: el healthcheck sondearía un puerto
    que nadie declaró. Con -Target vacío (no habrá cambio) no agrega nada.

    SwitchPlaceholders lleva el PORT con que se verificará el destino: Switch-Release.sh lo exige
    en el .env del destino antes de mover 'current' (ADR 0027 §4).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$List,
        [AllowEmptyString()][string]$Target = '',
        [Parameter(Mandatory)]$Config
    )

    $notes = [ordered]@{}
    if (-not $Target) { return @{ Notes = $notes; Actions = @() } }

    $cur = $List.Releases | Where-Object { $_.Release -ceq $List.Current } | Select-Object -First 1
    $tgt = $List.Releases | Where-Object { $_.Release -ceq $Target } | Select-Object -First 1
    $cd = if ($cur -and $cur.Details) { $cur.Details } else { @{} }
    $td = if ($tgt -and $tgt.Details) { $tgt.Details } else { @{} }
    $cEnv = "$($cd['env'])"
    $tEnv = "$($td['env'])"
    $tLink = "$($td['envlink'])"

    # Lo que vuelve con el release: todo lo que vive dentro de su carpeta.
    $vuelve = @('el código del release')
    if ($tEnv -eq 'file') { $vuelve += 'su .env' }
    if ($td['ecosystem']) { $vuelve += "su $($td['ecosystem'])" }
    $vuelveText = if ($vuelve.Count -gt 1) { ($vuelve[0..($vuelve.Count - 2)] -join ', ') + ' y ' + $vuelve[-1] } else { $vuelve[0] }
    $notes['Vuelve'] = New-DeployPlanRow $vuelveText 'info'

    # De dónde sale la configuración, y qué claves cambian (solo nombres).
    $compareKeys = $false
    if ($tEnv -eq 'shared' -and $cEnv -eq 'shared') {
        $notes['Config'] = New-DeployPlanRow 'sale de shared/.env del servidor y no cambia con el rollback' 'info'
    } elseif ($tEnv -eq 'external' -and $cEnv -eq 'external' -and $tLink -ceq "$($cd['envlink'])") {
        # ADR 0027 §3: un enlace a otro sitio es un aviso aunque los dos releases lo compartan; el
        # módulo no administra ese archivo y quien confirma tiene que verlo.
        $notes['Config'] = New-DeployPlanRow "el .env de los dos releases enlaza a $tLink, fuera del release y de shared/: no vuelve con el rollback, es el mismo archivo antes y después" 'warn'
        $compareKeys = $true
    } elseif ($tEnv -eq 'none') {
        $notes['Config'] = New-DeployPlanRow 'el release destino no tiene .env' 'warn'
    } elseif ($tEnv -eq 'external') {
        # Lo eligió quien opera el servidor y el módulo no lo administra: se nombra, no se bloquea.
        $notes['Config'] = New-DeployPlanRow "el .env del destino enlaza a $tLink, fuera del release y de shared/: no vuelve con el rollback" 'warn'
        $compareKeys = $true
    } elseif ($tEnv -eq 'shared') {
        $notes['Config'] = New-DeployPlanRow 'el destino lee shared/.env del servidor; el release activo trae su propio .env' 'warn'
        $compareKeys = $true
    } elseif ($cEnv -eq 'shared') {
        $notes['Config'] = New-DeployPlanRow 'el destino trae su propio .env; el release activo lee shared/.env del servidor' 'warn'
        $compareKeys = $true
    } else {
        $notes['Config'] = New-DeployPlanRow 'vuelve el .env del release destino (se comparan solo los nombres de las claves)' 'info'
        $compareKeys = $true
    }
    if ($compareKeys -and $cd.ContainsKey('envkeys') -and $td.ContainsKey('envkeys')) {
        $split = { param($v) @("$v" -split ',' | Where-Object { $_ }) }
        $cKeys = & $split $cd['envkeys']
        $tKeys = & $split $td['envkeys']
        $soloActual = @($cKeys | Where-Object { $_ -cnotin $tKeys })
        $soloDestino = @($tKeys | Where-Object { $_ -cnotin $cKeys })
        if ($soloActual.Count -eq 0 -and $soloDestino.Count -eq 0) {
            $notes['Claves'] = New-DeployPlanRow 'las mismas en los dos releases' 'ok'
        } else {
            if ($soloActual.Count -gt 0) {
                $notes['Solo en actual'] = New-DeployPlanRow "$($soloActual -join ', ') (el destino no las tiene)" 'info'
            }
            if ($soloDestino.Count -gt 0) {
                $notes['Solo en destino'] = New-DeployPlanRow "$($soloDestino -join ', ') (vuelven con el destino)" 'info'
            }
        }
    }

    # El puerto del destino es el que sondea el healthcheck; nginx sigue en el del activo.
    $cPort = "$($cd['port'])"
    $tPort = "$($td['port'])"
    if (-not $tPort) {
        $why = switch ($tEnv) {
            'none'     { 'el release destino no tiene .env' }
            'shared'   { 'shared/.env no declara PORT o no se puede leer' }
            'external' { "el .env del destino enlaza a $tLink, que no declara PORT o no se puede leer" }
            default    { 'el .env del release destino no declara PORT' }
        }
        $notes['Puerto'] = New-DeployPlanRow "no se puede determinar: $why" 'error'
    } elseif (-not $cPort -or $cPort -eq $tPort) {
        $notes['Puerto'] = New-DeployPlanRow $(if ($cPort) { "$tPort (el mismo)" } else { $tPort }) 'ok'
    } else {
        $notes['Puerto'] = New-DeployPlanRow "$cPort -> ${tPort}: nginx sigue apuntando a $cPort; ajústelo si sirve esta API" 'warn'
    }

    $notes['Base de datos'] = New-DeployPlanRow 'no vuelve atrás: si el release activo aplicó migraciones, el destino tiene que funcionar con ese esquema' 'warn'
    $notes['No vuelve'] = New-DeployPlanRow 'shared/ (incluido un .env compartido) y la versión de Node del servidor' 'muted'

    $portText = if ($tPort) { $tPort } else { '?' }
    $hc = "http://127.0.0.1:$portText$($Config.BasePath)/health"
    $restart = if ($Config.ProcessManager -eq 'pm2') {
        "Reiniciar por el mismo camino del despliegue: pm2 delete + start desde current + save"
    } else {
        "Reiniciar por el mismo camino del despliegue: systemctl restart $($Config.Name)"
    }
    $actions = @(
        $restart
        "Healthcheck en $hc ($($Config.HealthRetries) intentos cada $($Config.HealthInterval)s)"
        "Comprobar que los procesos de $($Config.Name) corren desde releases/${Target}: directorio, script y opciones de arranque"
    )
    return @{ Notes = $notes; Actions = $actions; SwitchPlaceholders = @{ '__EXPECTED_PORT__' = $tPort } }
}

function ConvertTo-NodeProcessCheck {
    <#
    .SYNOPSIS
    Puro: interpreta Test-NodeProcessRelease.sh. Verifica solo si todos los procesos de la app
    corren desde releases/<Release>: su directorio de trabajo, el script que ejecutan y las
    opciones y argumentos con que arrancaron.
    .DESCRIPTION
    Un proceso que corre desde otro release es un fallo aunque el healthcheck esté en verde: el
    healthcheck no dice qué release responde. Tampoco basta el directorio: un ecosystem con cwd
    en current y el script fijado a otro release corre el código de ese otro release. Ni el
    script: con --eval el código no está en ningún archivo, y un --require o un argumento puede
    cargar uno de otro release. Lo que no se puede verificar es un fallo: se rechaza, no se
    interpreta.

    Tampoco se interpreta una salida que no está completa: si el sondeo terminó con un código
    distinto de 0 (255 es ssh que no conectó o se cortó) o falta su marca de fin PROBE:end,
    podría faltar justo el proceso que corre desde otro release. ExitCode es el de ssh.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()][string[]]$Lines,
        [Parameter(Mandatory)][int]$ExitCode,
        [Parameter(Mandatory)][string]$Release,
        [Parameter(Mandatory)][string]$ProcessManager
    )

    # Lo que respondió un sondeo que falló no se repite: puede traer datos del servidor.
    if ($ExitCode -eq 255) {
        return [pscustomobject]@{ Level = 'error'; Text = "ssh no pudo conectar para el sondeo de procesos, o la conexión se cortó (código 255)" }
    }
    if ($ExitCode -ne 0) {
        return [pscustomobject]@{ Level = 'error'; Text = "el sondeo de procesos terminó con código ${ExitCode}: su salida no está completa" }
    }
    $all = @($Lines | ForEach-Object { "$_".TrimEnd("`r") })
    if ($all -notcontains 'PROBE:end') {
        return [pscustomobject]@{ Level = 'error'; Text = "la salida del sondeo de procesos llegó incompleta: le falta su marca de fin" }
    }
    if ($all -contains 'PM:unavailable') {
        return [pscustomobject]@{ Level = 'error'; Text = "no se encontró $ProcessManager en el servidor para comprobar desde qué release corren los procesos" }
    }
    if ($all -contains 'PM:unreadable') {
        return [pscustomobject]@{ Level = 'error'; Text = "no se pudo leer la lista de procesos de $ProcessManager" }
    }

    # Sin el campo del arranque, la línea no dice si se pudo leer: cuenta como ilegible.
    $procs = foreach ($l in $all) {
        if ($l -match '^PROC:(.*)$') {
            $f = $Matches[1] -split "`t"
            if ($f.Count -ge 4) {
                [pscustomobject]@{
                    Name = $f[0]; Pid = $f[1]; Release = $f[2]; Code = $f[3]
                    Start = if ($f.Count -ge 5) { $f[4] } else { '?' }
                    Foreign = @(if ($f.Count -ge 6) { $f[5..($f.Count - 1)] })
                }
            }
        }
    }
    $procs = @($procs)
    if ($procs.Count -eq 0) {
        return [pscustomobject]@{ Level = 'error'; Text = "no hay procesos de la app en $ProcessManager" }
    }

    $bad = foreach ($p in $procs) {
        $who = "$($p.Name) (pid $($p.Pid))"
        if ($p.Release -cne $Release) {
            switch -Regex ($p.Release) {
                '^-$'   { "$($p.Name) no está corriendo"; break }
                '^\?$'  { "${who}: no se pudo leer su directorio de trabajo"; break }
                '^!'    { "$who corre desde $($p.Release.Substring(1))"; break }
                default { "$who corre desde releases/$($p.Release)" }
            }
            continue
        }
        # Con --eval y compañía el código no sale de un archivo: no hay script que comparar.
        if ($p.Start -cne '-') {
            if ($p.Start -ceq '?') { "${who}: no se pudo leer con qué opciones arrancó" }
            else { "$who arranca con $($p.Start): el código que corre no sale de un archivo del release y no se puede verificar" }
            continue
        }
        if ($p.Code -cne $Release) {
            switch -Regex ($p.Code) {
                '^[-?]$' { "${who}: no se pudo leer qué script ejecuta"; break }
                '^!'     { "$who corre desde releases/$Release, pero su script está fuera de releases/: $($p.Code.Substring(1))"; break }
                default  { "$who corre desde releases/$Release, pero su script viene de releases/$($p.Code)" }
            }
            continue
        }
        $other = @($p.Foreign | Where-Object { ($_ -split '/', 2)[0] -cne $Release }) | Select-Object -First 1
        if ($other) { "$who corre desde releases/$Release, pero un argumento de su arranque apunta a releases/$other" }
    }
    $bad = @($bad)
    if ($bad.Count -gt 0) {
        return [pscustomobject]@{ Level = 'error'; Text = ("no todos los procesos corren desde releases/${Release}: " + ($bad -join '; ')) }
    }
    $names = ($procs | ForEach-Object { $_.Name }) -join ', '
    return [pscustomobject]@{ Level = 'ok'; Text = "$($procs.Count) proceso(s) corriendo desde releases/${Release} ($names)" }
}

function Get-NodeApiManualRestart {
    <#
    .SYNOPSIS
    Puro: el comando para levantar a mano el release al que apunta 'current', igual que el despliegue.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$AppDir,
        [Parameter(Mandatory)][string]$Server,
        [AllowEmptyString()][string]$Ecosystem = ''
    )

    $current = Format-BashArgument "$AppDir/current"
    $name = Format-BashArgument "$($Config.Name)"
    if ($Config.ProcessManager -ne 'pm2') {
        return Format-SshCommand -Server $Server -Command "sudo systemctl restart $name"
    }
    if ($Ecosystem) {
        $eco = Format-BashArgument $Ecosystem
        return Format-SshCommand -Server $Server -Command "cd $current && pm2 delete $eco; pm2 start $eco --update-env && pm2 save"
    }
    $entry = Format-BashArgument "$AppDir/current/$($Config.Entrypoint)"
    return Format-SshCommand -Server $Server -Command ("cd $current && pm2 delete $name; set -a && . ./.env && set +a && " +
        "pm2 start $entry --name $name --cwd $current --update-env && pm2 save")
}

function Invoke-NodeApiActivation {
    <#
    .SYNOPSIS
    Después de mover 'current': reiniciar como el despliegue, healthcheck en el puerto del release
    y comprobar desde qué release corren los procesos. Devuelve @{ Level; Text }.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Release,
        $Info,
        [Parameter(Mandatory)]$Context
    )

    $cfg = $Context.Config
    $ssh = $Context.Ssh
    $sshArgs = @{ User = $ssh.User; IP = $ssh.HostName; Port = $ssh.Port; KeyPath = $ssh.IdentityFile }
    $port = if ($Info -and $Info.Details) { "$($Info.Details['port'])" } else { '' }
    if (-not $port) {
        return [pscustomobject]@{ Level = 'error'; Text = "no se conoce el puerto de $Release" }
    }

    Write-Host "  Reiniciando ($($cfg.ProcessManager)) desde current -> releases/$Release..." -ForegroundColor Cyan
    $manage = New-NodeProcessScript -AppDir $Context.AppDir -Name $cfg.Name -ProcessManager $cfg.ProcessManager `
        -Entrypoint $cfg.Entrypoint -Port $port -User $ssh.User
    $code = Invoke-RemoteScript -ScriptContent $manage @sshArgs -ScriptPrefix 'psdevops_manage_nodeapi_'
    if ($code -ne 0) {
        return [pscustomobject]@{ Level = 'error'; Text = "el reinicio con $($cfg.ProcessManager) falló (código $code)" }
    }

    $hc = New-NodeHealthcheck -Port $port -BasePath $cfg.BasePath -Retries $cfg.HealthRetries -Interval $cfg.HealthInterval
    Write-Host "  Verificando: $($hc.Url)" -ForegroundColor Cyan
    $code = Invoke-RemoteScript -ScriptContent $hc.Script @sshArgs -ScriptPrefix 'psdevops_health_nodeapi_'
    if ($code -ne 0) {
        return [pscustomobject]@{ Level = 'error'; Text = "el healthcheck falló en $($hc.Url)" }
    }

    Write-Host "  Comprobando desde qué release corren los procesos..." -ForegroundColor Cyan
    $probe = Get-BashScript -ScriptName 'Test-NodeProcessRelease.sh' -Placeholders @{
        '__APP_DIR__'         = $Context.AppDir
        '__NAME__'            = $cfg.Name
        '__PROCESS_MANAGER__' = $cfg.ProcessManager
    }
    $run = Invoke-RemoteScriptCapture -ScriptContent $probe @sshArgs -ScriptPrefix 'psdevops_procs_nodeapi_' -WithExitCode
    $procs = ConvertTo-NodeProcessCheck -Lines $run.Lines -ExitCode $run.ExitCode -Release $Release -ProcessManager $cfg.ProcessManager
    if ($procs.Level -ne 'ok') { return $procs }

    return [pscustomobject]@{ Level = 'ok'; Text = "$($hc.Url) responde y $($procs.Text)" }
}

function Invoke-NodeApiReleaseCommand {
    <#
    .SYNOPSIS
    -ShowReleases y -RollbackTo de Publish-NodeApi (ADR 0026, ADR 0027).
    .PARAMETER Mode
    ShowReleases | RollbackPlan | RollbackApply (el parameter set del cmdlet).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('ShowReleases', 'RollbackPlan', 'RollbackApply')][string]$Mode,
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$EnvFile,
        [string]$RollbackTo = '',
        [switch]$AutoApprove
    )

    $cfg = Resolve-NodeApiReleaseConfig -ProjectRoot $ProjectRoot
    $server = Resolve-DeployTargetFromEnv -ProjectRoot $ProjectRoot -EnvFile $EnvFile -Cmdlet 'Publish-NodeApi'
    $ssh = Read-SSHConfig -HostAlias $server
    $appDir = "/opt/app/$($cfg.Name)"
    $context = @{ Config = $cfg; Ssh = $ssh; AppDir = $appDir; Server = $server }
    $activate = {
        param($Release, $Info, $Ctx)
        Invoke-NodeApiActivation -Release $Release -Info $Info -Context $Ctx
    }

    Invoke-ReleaseCommand -Mode $Mode -Cmdlet 'Publish-NodeApi' -Name $cfg.Name -Server $server -Ssh $ssh `
        -AppDir $appDir -Kind 'NodeApi' -CheckPlaceholders @{ '__ENTRYPOINT__' = $cfg.Entrypoint } `
        -SwitchPlaceholders @{ '__USE_SUDO__' = $(if ($cfg.UseSudo) { '1' } else { '0' }) } `
        -EnvFile $EnvFile -ProjectRoot $ProjectRoot -RollbackTo $RollbackTo -AutoApprove:$AutoApprove -Context $context `
        -PlanDetails {
            param($List, $Target, $Ctx)
            Get-NodeApiRollbackDetails -List $List -Target $Target -Config $Ctx.Config
        } `
        -AfterSwitch $activate -AfterRevert $activate `
        -ManualRestart {
            param($Release, $Info, $Ctx)
            $eco = if ($Info -and $Info.Details) { "$($Info.Details['ecosystem'])" } else { '' }
            Get-NodeApiManualRestart -Config $Ctx.Config -AppDir $Ctx.AppDir -Server $Ctx.Server -Ecosystem $eco
        }
}
