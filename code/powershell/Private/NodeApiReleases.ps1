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
#     (Manage-NodeProcess.sh) y se hace el healthcheck en el puerto del destino. Con
#     health.releaseField la respuesta tiene que decir el release destino: es lo que prueba que la
#     respuesta del healthcheck la generó su código (ADR 0027 §6). Después se buscan las fallas
#     operativas: un proceso que no se reinició o corre desde otro release (directorio y script),
#     un arranque con código en línea y otro proceso en el puerto (Test-NodeProcessRelease.sh).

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
        ReleaseField   = Resolve-NodeHealthReleaseField -PublishConfig $deployConfig
        BasePath       = Resolve-ApiBasePath -PackageJson $pkg -PublishConfig $deployConfig
    }
}

function Resolve-NodeHealthReleaseField {
    <#
    .SYNOPSIS
    health.releaseField de publish.yaml: el campo del JSON del healthcheck que dice qué release
    responde. Vacío si no se declara.
    .DESCRIPTION
    La app lo lee del archivo RELEASE de su propio directorio de código (relativo a su fuente,
    nunca al cwd ni a una variable de entorno): si corre otro código, responde otro release. Es
    lo que prueba que la respuesta del healthcheck la generó el código del release (ADR 0027
    §6). Un valor que no es un nombre de campo simple falla aquí, antes de tocar el servidor;
    declararlo sin valor no es lo mismo que no declararlo.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()]$PublishConfig)

    $health = if ($PublishConfig) { $PublishConfig.health } else { $null }
    if (-not $health) { return '' }
    $declared = if ($health -is [System.Collections.IDictionary]) { $health.Contains('releaseField') }
                else { [bool]$health.PSObject.Properties['releaseField'] }
    if (-not $declared) { return '' }

    $v = $health.releaseField
    if ($v -is [string] -and $v -cmatch '^[A-Za-z_][A-Za-z0-9_-]*$') { return $v }
    $found = if ($null -eq $v) { 'nada' }
             elseif ($v -is [string]) { "'$v'" }
             else { "un valor de tipo $($v.GetType().Name)" }
    throw ("health.releaseField en publish.yaml tiene que ser el nombre de un campo del JSON del healthcheck " +
        "(letras, números, '_' o '-'; sin puntos ni espacios), por ejemplo 'release'. Se encontró: $found.")
}

function Get-NodeReleaseIdentityRow {
    <#
    .SYNOPSIS
    Puro: la fila del plan que dice si la verificación prueba qué código responde.
    .DESCRIPTION
    Sin health.releaseField es un aviso, no un bloqueo: la verificación detecta fallas operativas
    comunes, pero no prueba qué código responde (ADR 0027 §6).
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyString()][string]$ReleaseField = '',
        [Parameter(Mandatory)][string]$Release
    )

    if (-not $ReleaseField) {
        return New-DeployPlanRow 'sin health.releaseField, la verificación solo detecta fallas operativas comunes y no prueba qué código responde' 'warn'
    }
    return New-DeployPlanRow "el healthcheck tiene que responder $ReleaseField=$Release (health.releaseField)" 'ok'
}

function New-NodeProcessScript {
    <#
    .SYNOPSIS
    Manage-NodeProcess.sh con los placeholders del despliegue: el proceso arranca desde 'current'.
    .DESCRIPTION
    Lo usan el despliegue y el rollback. Que sea el mismo es la garantía contra la trampa de pm2:
    con delete + start desde 'current' + save, pm2 no se queda con la ruta resuelta de un release
    anterior (#110).

    -EcosystemCheck: enforce (default) = con un ecosystem cuyas apps no tienen el cwd en
    'current', el script sale con 7 (8 si no se pudo evaluar) antes de 'pm2 delete' (#148); warn =
    solo avisa. warn es para la vuelta automática de un rollback: el release de origen ya corría
    así, y dejarlo sin arrancar sería peor.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$AppDir,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$ProcessManager,
        [Parameter(Mandatory)][string]$Entrypoint,
        [Parameter(Mandatory)][string]$Port,
        [Parameter(Mandatory)][string]$User,
        [ValidateSet('enforce', 'warn')][string]$EcosystemCheck = 'enforce'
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
        '__ECOSYSTEM_CHECK__' = $EcosystemCheck
    }
}

function New-NodeHealthcheck {
    <#
    .SYNOPSIS
    La URL del healthcheck de una API y el Healthcheck.sh que la sondea con health.retries/interval.
    .DESCRIPTION
    Con -ReleaseField, Healthcheck.sh devuelve además el cuerpo de la respuesta (una línea
    HEALTH:body:<base64>), para que ConvertTo-NodeHealthCheck lea el release que responde.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Port,
        [AllowEmptyString()][string]$BasePath = '',
        [int]$Retries = 6,
        [int]$Interval = 3,
        [AllowEmptyString()][string]$ReleaseField = ''
    )

    $url = "http://127.0.0.1:$Port$BasePath/health"
    $script = Get-BashScript -ScriptName 'Healthcheck.sh' -Placeholders @{
        '__HEALTHURL__'   = $url
        '__RETRIES__'     = "$Retries"
        '__INTERVAL__'    = "$Interval"
        '__RETURN_BODY__' = $(if ($ReleaseField) { '1' } else { '0' })
    }
    return [pscustomobject]@{ Url = $url; Script = $script; Retries = $Retries; Interval = $Interval; ReleaseField = $ReleaseField }
}

function ConvertTo-NodeHealthCheck {
    <#
    .SYNOPSIS
    Puro: interpreta Healthcheck.sh. Sin -ReleaseField basta con que responda; con él, la
    respuesta tiene que ser un objeto JSON con ese campo igual a -Release.
    .DESCRIPTION
    El campo prueba qué código generó la respuesta (ADR 0027 §6): la app lo lee del RELEASE de su
    propio directorio de código. Un release distinto, un campo que falta o un cuerpo que no es un
    objeto JSON son un fallo. Del cuerpo solo se muestra el valor del campo, sin caracteres de
    control y acotado: el resto puede traer datos de la app. El nombre del campo se compara
    respetando mayúsculas, como JSON.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()][string[]]$Lines,
        [Parameter(Mandatory)][int]$ExitCode,
        [Parameter(Mandatory)][string]$Url,
        [AllowEmptyString()][string]$ReleaseField = '',
        [Parameter(Mandatory)][string]$Release
    )

    $fail = { param($t) [pscustomobject]@{ Level = 'error'; Text = $t } }
    if ($ExitCode -ne 0) { return & $fail "el healthcheck falló en $Url" }
    if (-not $ReleaseField) { return [pscustomobject]@{ Level = 'ok'; Text = "$Url responde" } }

    $want = "$ReleaseField=$Release"
    $b64 = @($Lines | ForEach-Object { "$_".TrimEnd("`r") } | Where-Object { $_ -like 'HEALTH:body:*' }) | Select-Object -Last 1
    if ($null -eq $b64) {
        return & $fail "$Url responde, pero el healthcheck no devolvió su respuesta para leer el campo '$ReleaseField'; se esperaba $want"
    }
    try {
        $body = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64.Substring('HEALTH:body:'.Length)))
    } catch {
        return & $fail "$Url responde, pero su respuesta no se pudo leer; se esperaba $want"
    }

    $obj = $null
    if ($body.TrimStart().StartsWith('{')) {
        try { $obj = ConvertFrom-Json -InputObject $body -ErrorAction Stop } catch { $obj = $null }
    }
    if ($obj -isnot [System.Management.Automation.PSCustomObject]) {
        return & $fail "$Url responde, pero no con un objeto JSON que tenga el campo '$ReleaseField' (health.releaseField); se esperaba $want"
    }
    $prop = @($obj.PSObject.Properties | Where-Object { $_.Name -ceq $ReleaseField }) | Select-Object -First 1
    if (-not $prop) {
        return & $fail "$Url responde, pero su respuesta no tiene el campo '$ReleaseField' (health.releaseField): no dice qué release responde; se esperaba $want"
    }
    if ($prop.Value -isnot [string]) {
        return & $fail "$Url responde, pero el campo '$ReleaseField' no es un texto; se esperaba $want"
    }
    if ($prop.Value -cne $Release) {
        $got = $prop.Value -replace '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', ' '
        if ($got.Length -gt 80) { $got = $got.Substring(0, 80) + '...' }
        return & $fail ("$Url responde con $ReleaseField=$got, pero se esperaba ${want}: " +
            "el código que responde no es el de releases/$Release")
    }
    return [pscustomobject]@{ Level = 'ok'; Text = "$Url responde con $want" }
}

function Invoke-NodeHealthcheck {
    <#
    .SYNOPSIS
    El healthcheck del despliegue y del rollback: Healthcheck.sh en el servidor, su salida en
    pantalla (sin el cuerpo) y ConvertTo-NodeHealthCheck. Devuelve @{ Level; Text; Url }.
    .PARAMETER Ssh
    @{ User; IP; Port; KeyPath }, como Invoke-RemoteScriptCapture.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Port,
        [AllowEmptyString()][string]$BasePath = '',
        [int]$Retries = 6,
        [int]$Interval = 3,
        [AllowEmptyString()][string]$ReleaseField = '',
        [Parameter(Mandatory)][string]$Release,
        [Parameter(Mandatory)][hashtable]$Ssh
    )

    $hc = New-NodeHealthcheck -Port $Port -BasePath $BasePath -Retries $Retries -Interval $Interval -ReleaseField $ReleaseField
    $run = Invoke-RemoteScriptCapture -ScriptContent $hc.Script @Ssh -ScriptPrefix 'psdevops_health_nodeapi_' -WithExitCode
    foreach ($line in @($run.Lines)) {
        $l = "$line"
        if ($l -like 'HEALTH:body:*') { continue }
        if ($l -match '^ERROR') { Write-Host $l -ForegroundColor Red } else { Write-Host $l }
    }
    $r = ConvertTo-NodeHealthCheck -Lines $run.Lines -ExitCode $run.ExitCode -Url $hc.Url -ReleaseField $ReleaseField -Release $Release
    return [pscustomobject]@{ Level = $r.Level; Text = $r.Text; Url = $hc.Url }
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
    en el .env del destino antes de mover 'current' (ADR 0027 §4). Con pm2 lleva también
    __ECOSYSTEM_CWD__=1: el cambio vuelve a revisar, bajo el bloqueo, que cada app del ecosystem
    del destino tenga su cwd en 'current' (#148). Un destino que no pasa ya bloquea en el plan
    (ecocwd en DETAIL).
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
    # Un destino cuyo ecosystem lo anclaría a releases/ no se activa (#148): pm2 seguiría corriendo
    # ese release después de cualquier cambio de 'current'.
    $ecoRc = "$($td['ecocwd'])"
    if ($Config.ProcessManager -eq 'pm2' -and $ecoRc -in '7', '8') {
        $eco = if ($td['ecosystem']) { "$($td['ecosystem'])" } else { 'el ecosystem' }
        $why = "$($td['ecocwdwhy'])"
        $text = if ($ecoRc -eq '7') {
            "$eco del destino no declara un cwd dentro de current, o tiene el script en releases/, en: $why. " +
            "pm2 quedaría anclado a ese release (#110); el rollback no procede. Corríjalo en un release nuevo " +
            "(cwd en current, o runtime.processes en publish.yaml) y despliéguelo"
        } else {
            "no se pudo evaluar $eco del destino ($why): pm2 tampoco podría cargarlo; el rollback no procede"
        }
        $notes['Ecosystem'] = New-DeployPlanRow $text 'error'
    }

    $field = "$($Config.ReleaseField)"
    $notes['Identidad'] = Get-NodeReleaseIdentityRow -ReleaseField $field -Release $Target

    $portText = if ($tPort) { $tPort } else { '?' }
    $hc = "http://127.0.0.1:$portText$($Config.BasePath)/health"
    $restart = if ($Config.ProcessManager -eq 'pm2') {
        "Reiniciar por el mismo camino del despliegue: pm2 delete + start desde current + save"
    } else {
        "Reiniciar por el mismo camino del despliegue: systemctl restart $($Config.Name)"
    }
    $health = "Healthcheck en $hc ($($Config.HealthRetries) intentos cada $($Config.HealthInterval)s)"
    if ($field) { $health += ", que tiene que responder $field=$Target (health.releaseField)" }
    $actions = @(
        $restart
        $health
        ("Comprobar que los procesos de $($Config.Name) corren desde releases/${Target} (directorio y script), " +
            "que ninguno arranca con código en línea (--eval y parecidos) y que el puerto $portText lo atiende uno de ellos")
    )
    $switch = @{ '__EXPECTED_PORT__' = $tPort }
    if ($Config.ProcessManager -eq 'pm2') { $switch['__ECOSYSTEM_CWD__'] = '1' }
    return @{ Notes = $notes; Actions = $actions; SwitchPlaceholders = $switch }
}

function ConvertTo-NodeProcessCheck {
    <#
    .SYNOPSIS
    Puro: interpreta Test-NodeProcessRelease.sh. Busca las fallas operativas después de reiniciar:
    un proceso de la app que no corre desde releases/<Release> (su directorio de trabajo o el
    script que ejecuta), uno que arrancó con código en línea, y otro proceso en el puerto.
    .DESCRIPTION
    No prueba qué código responde: eso lo prueba health.releaseField, en el healthcheck (ADR 0027
    §6). La configuración de arranque del operador (opciones de node, módulos que se precargan)
    se toma como confiable y no se analiza; solo se rechazan los arranques cuyo código no sale de
    un archivo (--eval y parecidos), porque ahí no hay script que comparar.

    El puerto (-Port, el del healthcheck) lo tiene que atender un proceso verificado: con systemd
    el MainPID o un descendiente suyo; con pm2 en modo fork, uno de los procesos de la app; en
    modo cluster el socket lo tiene el daemon de pm2, y vale solo si la app corre en ese modo y
    sus workers pasan. Si no se puede saber quién lo atiende, es un fallo.

    No se interpreta una salida que no está completa: si el sondeo terminó con un código distinto
    de 0 (255 es ssh que no conectó o se cortó) o falta su marca de fin PROBE:end, podría faltar
    justo el proceso que corre desde otro release. ExitCode es el de ssh.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()][string[]]$Lines,
        [Parameter(Mandatory)][int]$ExitCode,
        [Parameter(Mandatory)][string]$Release,
        [Parameter(Mandatory)][string]$ProcessManager,
        [Parameter(Mandatory)][string]$Port
    )

    $fail = { param($t) [pscustomobject]@{ Level = 'error'; Text = $t } }
    # Lo que respondió un sondeo que falló no se repite: puede traer datos del servidor.
    if ($ExitCode -eq 255) { return & $fail "ssh no pudo conectar para el sondeo de procesos, o la conexión se cortó (código 255)" }
    if ($ExitCode -ne 0) { return & $fail "el sondeo de procesos terminó con código ${ExitCode}: su salida no está completa" }
    $all = @($Lines | ForEach-Object { "$_".TrimEnd("`r") })
    if ($all -notcontains 'PROBE:end') { return & $fail "la salida del sondeo de procesos llegó incompleta: le falta su marca de fin" }
    if ($all -contains 'PM:unavailable') { return & $fail "no se encontró $ProcessManager en el servidor para comprobar desde qué release corren los procesos" }
    if ($all -contains 'PM:unreadable') { return & $fail "no se pudo leer la lista de procesos de $ProcessManager" }
    if ($all -contains 'PM:ecosystem') { return & $fail "no se pudo leer el ecosystem de current para saber qué procesos son de la app" }

    # Sin el campo del arranque, la línea no dice si se pudo leer: cuenta como ilegible.
    $procs = @(foreach ($l in $all) {
        if ($l -match '^PROC:(.*)$') {
            $f = $Matches[1] -split "`t"
            if ($f.Count -ge 4) {
                [pscustomobject]@{
                    Name = $f[0]; Pid = $f[1]; Release = $f[2]; Code = $f[3]
                    Start = if ($f.Count -ge 5) { $f[4] } else { '?' }
                    Mode  = if ($f.Count -ge 6) { $f[5] } else { '-' }
                }
            }
        }
    })
    if ($procs.Count -eq 0) { return & $fail "no hay procesos de la app en $ProcessManager" }

    $bad = @(foreach ($p in $procs) {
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
        }
    })
    if ($bad.Count -gt 0) {
        return & $fail ("no todos los procesos corren desde releases/${Release}: " + ($bad -join '; '))
    }

    # Quién atiende el puerto del healthcheck: el healthcheck solo dice que alguien respondió.
    $listen = @($all | Where-Object { $_ -like 'LISTEN:*' } | ForEach-Object { $_.Substring('LISTEN:'.Length) })
    if ($listen.Count -eq 0) { return & $fail "el sondeo de procesos no dijo quién escucha en el puerto $Port" }
    if ($listen -contains '?') {
        return & $fail "no se pudo identificar qué proceso escucha en el puerto ${Port}: no se puede comprobar que lo atiende la app"
    }
    if ($listen -contains 'none') { return & $fail "ningún proceso escucha en el puerto $Port" }

    $cluster = @($procs | Where-Object { $_.Mode -ceq 'cluster' }).Count -gt 0
    $okText = [System.Collections.Generic.List[string]]::new()
    $badText = [System.Collections.Generic.List[string]]::new()
    foreach ($l in $listen) {
        $f = $l -split "`t", 3
        $lpid = $f[0]
        $role = if ($f.Count -ge 2) { $f[1] } else { 'other' }
        $comm = if ($f.Count -ge 3) { $f[2] -replace '[\p{Cc}\p{Cf}]', ' ' } else { '?' }
        if ($comm.Length -gt 40) { $comm = $comm.Substring(0, 40) + '...' }
        $byPid = @($procs | Where-Object { $_.Pid -ceq $lpid }) | Select-Object -First 1
        if ($role -ceq 'app' -and $byPid) {
            $okText.Add("$($byPid.Name) (pid $lpid)")
        } elseif ($role -ceq 'child' -and $ProcessManager -ne 'pm2') {
            $okText.Add("el pid $lpid ($comm), hijo de $($procs[0].Name)")
        } elseif ($role -ceq 'child') {
            $badText.Add("el puerto $Port lo atiende el pid $lpid ($comm), hijo de un proceso de la app: con pm2 tiene que atenderlo el proceso mismo")
        } elseif ($role -ceq 'pm2' -and $ProcessManager -eq 'pm2' -and $cluster) {
            $okText.Add('el daemon de pm2 (modo cluster)')
        } elseif ($role -ceq 'pm2' -and $ProcessManager -eq 'pm2') {
            $badText.Add("el puerto $Port lo atiende el daemon de pm2 (pid $lpid), pero ningún proceso de la app corre en modo cluster")
        } else {
            $badText.Add("el puerto $Port lo atiende el pid $lpid ($comm), que no es de la app")
        }
    }
    if ($badText.Count -gt 0) { return & $fail ($badText -join '; ') }

    $names = @($procs | ForEach-Object { $_.Name } | Select-Object -Unique) -join ', '
    $listeners = @($okText | Select-Object -Unique) -join ' y '
    return [pscustomobject]@{ Level = 'ok'; Text = "$($procs.Count) proceso(s) corriendo desde releases/${Release} ($names); el puerto $Port lo atiende $listeners" }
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
    (con health.releaseField, la respuesta tiene que decir ese release) y buscar las fallas
    operativas de los procesos. Devuelve @{ Level; Text }.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Release,
        $Info,
        [Parameter(Mandatory)]$Context,
        # La vuelta automática de un rollback que no verificó: arranca el release de origen aunque
        # su ecosystem no tenga el cwd en 'current' (solo avisa); ya corría así (#148).
        [switch]$Revert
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
        -Entrypoint $cfg.Entrypoint -Port $port -User $ssh.User -EcosystemCheck $(if ($Revert) { 'warn' } else { 'enforce' })
    $code = Invoke-RemoteScript -ScriptContent $manage @sshArgs -ScriptPrefix 'psdevops_manage_nodeapi_'
    if ($code -eq 7) {
        return [pscustomobject]@{ Level = 'error'; Text = ("pm2 no se tocó: el ecosystem de releases/$Release no declara un cwd " +
            "dentro de current en cada app, o tiene el script en releases/ (la salida anterior dice cuál y cómo corregirlo)") }
    }
    if ($code -eq 8) {
        return [pscustomobject]@{ Level = 'error'; Text = "pm2 no se tocó: no se pudo evaluar el ecosystem de releases/$Release (la salida anterior dice por qué)" }
    }
    if ($code -ne 0) {
        return [pscustomobject]@{ Level = 'error'; Text = "el reinicio con $($cfg.ProcessManager) falló (código $code)" }
    }

    Write-Host "  Verificando: http://127.0.0.1:$port$($cfg.BasePath)/health" -ForegroundColor Cyan
    $health = Invoke-NodeHealthcheck -Port $port -BasePath "$($cfg.BasePath)" -Retries $cfg.HealthRetries `
        -Interval $cfg.HealthInterval -ReleaseField "$($cfg.ReleaseField)" -Release $Release -Ssh $sshArgs
    if ($health.Level -ne 'ok') { return [pscustomobject]@{ Level = 'error'; Text = $health.Text } }

    Write-Host "  Comprobando los procesos y quién atiende el puerto $port..." -ForegroundColor Cyan
    $probe = Get-BashScript -ScriptName 'Test-NodeProcessRelease.sh' -Placeholders @{
        '__APP_DIR__'         = $Context.AppDir
        '__NAME__'            = $cfg.Name
        '__PROCESS_MANAGER__' = $cfg.ProcessManager
        '__PORT__'            = $port
    }
    $run = Invoke-RemoteScriptCapture -ScriptContent $probe @sshArgs -ScriptPrefix 'psdevops_procs_nodeapi_' -WithExitCode
    $procs = ConvertTo-NodeProcessCheck -Lines $run.Lines -ExitCode $run.ExitCode -Release $Release `
        -ProcessManager $cfg.ProcessManager -Port $port
    if ($procs.Level -ne 'ok') { return $procs }

    return [pscustomobject]@{ Level = 'ok'; Text = "$($health.Text) y $($procs.Text)" }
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
        [switch]$AutoApprove,
        # releases.keep (ADR 0033): con él, -ShowReleases marca lo que borraría -PruneReleases.
        [int]$Keep = 0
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
    $revert = {
        param($Release, $Info, $Ctx)
        Invoke-NodeApiActivation -Release $Release -Info $Info -Context $Ctx -Revert
    }

    # El listado de un rollback con pm2 evalúa el ecosystem del destino, y solo ese (#148): el de
    # los demás releases sería código que pm2 no va a cargar. Un nombre que no es de release no
    # se pasa al script (y no resolvería como destino de todos modos).
    $ecoTarget = if ($cfg.ProcessManager -eq 'pm2' -and $Mode -ne 'ShowReleases' -and
        $RollbackTo.Trim() -match '^[A-Za-z0-9._+-]+$') { $RollbackTo.Trim() } else { '' }
    # Resolve-RollbackTarget acepta 'previous' en cualquier capitalización; el script compara exacto.
    if ($ecoTarget -eq 'previous') { $ecoTarget = 'previous' }

    Invoke-ReleaseCommand -Mode $Mode -Cmdlet 'Publish-NodeApi' -Name $cfg.Name -Server $server -Ssh $ssh `
        -AppDir $appDir -Kind 'NodeApi' -CheckPlaceholders @{ '__ENTRYPOINT__' = $cfg.Entrypoint; '__ECOSYSTEM_ROLLBACK_TO__' = $ecoTarget } `
        -SwitchPlaceholders @{ '__USE_SUDO__' = $(if ($cfg.UseSudo) { '1' } else { '0' }) } `
        -EnvFile $EnvFile -ProjectRoot $ProjectRoot -RollbackTo $RollbackTo -AutoApprove:$AutoApprove -Context $context `
        -Keep $Keep -Unit $(if ($cfg.ProcessManager -eq 'systemd') { $cfg.Name } else { '' }) `
        -PlanDetails {
            param($List, $Target, $Ctx)
            Get-NodeApiRollbackDetails -List $List -Target $Target -Config $Ctx.Config
        } `
        -AfterSwitch $activate -AfterRevert $revert `
        -ManualRestart {
            param($Release, $Info, $Ctx)
            $eco = if ($Info -and $Info.Details) { "$($Info.Details['ecosystem'])" } else { '' }
            Get-NodeApiManualRestart -Config $Ctx.Config -AppDir $Ctx.AppDir -Server $Ctx.Server -Ecosystem $eco
        }
}
