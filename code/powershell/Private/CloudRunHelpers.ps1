# CloudRunHelpers.ps1
# Soporte de Publish-CloudRun: configuración, plantilla del servicio, gcloud y tráfico.
#
# Toda llamada a Google Cloud se hace suplantando la cuenta de despliegue del env file,
# así que una persona y un job de CI actúan con la misma identidad.

# Etiquetas de tráfico que administra el cmdlet. `candidata` da una URL propia a la
# revisión nueva para verificarla sin tráfico; `anterior` marca a cuál vuelve -Rollback.
$script:CloudRunCandidateTag = 'candidata'
$script:CloudRunPreviousTag  = 'anterior'

function Read-CloudRunConfig {
    <#
    .SYNOPSIS
        Lee y valida cloudrun.yaml (identidad del servicio y forma de desplegarlo).
    #>
    [CmdletBinding()]
    param([string]$Path = '.\cloudrun.yaml')

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "No se encontró '$Path'. Publish-CloudRun se ejecuta desde la carpeta de la API (code/api)."
    }
    if (-not (Get-Command -Name ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
        try { Import-Module powershell-yaml -ErrorAction Stop | Out-Null }
        catch { throw "Falta el módulo 'powershell-yaml'. Instale con: Install-Module powershell-yaml -Scope CurrentUser -Force" }
    }
    $config = ConvertFrom-Yaml (Get-Content -LiteralPath $Path -Raw)
    foreach ($key in 'service', 'template', 'version_file') {
        if (-not $config[$key]) { throw "'$Path' no declara '$key'." }
    }
    if (-not $config.dockerfile) { $config.dockerfile = 'Dockerfile' }
    if (-not $config.context)    { $config.context = '.' }
    foreach ($f in $config.template, $config.dockerfile, $config.version_file) {
        if (-not (Test-Path -LiteralPath $f)) { throw "'$Path' apunta a '$f', que no existe." }
    }
    return $config
}

function Get-CloudRunVersion {
    <#
    .SYNOPSIS
        Versión del componente, leída de su archivo de versión.
    .DESCRIPTION
        Sin -Pattern entiende pubspec.yaml y package.json. Con -Pattern (`version_pattern`
        en cloudrun.yaml) lee la versión de cualquier archivo de texto: la expresión
        regular debe tener un grupo de captura, y ese grupo es la versión. Sirve cuando
        la versión es una constante del código y no la del paquete.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [string]$Pattern)

    $raw = Get-Content -LiteralPath $Path -Raw
    $version = $null
    if ($Pattern) {
        $found = [regex]::Matches($raw, $Pattern, 'Multiline')
        if ($found.Count -gt 1) { throw "version_pattern coincide $($found.Count) veces en '$Path'; debe coincidir una sola vez." }
        if ($found.Count -eq 1) {
            if ($found[0].Groups.Count -lt 2) { throw "version_pattern debe tener un grupo de captura con la versión." }
            $version = $found[0].Groups[1].Value
        }
    }
    elseif ($Path -like '*.json') { $version = ($raw | ConvertFrom-Json).version }
    elseif ($raw -match '(?m)^version:\s*["'']?([^\s"''#]+)') { $version = $Matches[1] }
    if (-not $version) { throw "No se pudo leer la versión de '$Path'." }
    return ($version -split '\+')[0]
}

function Resolve-CloudRunTarget {
    <#
    .SYNOPSIS
        Destino del despliegue según el env file.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$EnvVars, [Parameter(Mandatory)][string]$EnvFile)

    foreach ($key in 'GCP_PROJECT', 'GCP_REGION', 'DEPLOY_SERVICE_ACCOUNT', 'IMAGE_REPOSITORY') {
        if (-not $EnvVars[$key]) { throw "'$EnvFile' no define $key." }
    }
    return @{
        Project        = $EnvVars['GCP_PROJECT']
        Region         = $EnvVars['GCP_REGION']
        ServiceAccount = $EnvVars['DEPLOY_SERVICE_ACCOUNT']
        Repository     = $EnvVars['IMAGE_REPOSITORY'].TrimEnd('/')
    }
}

function Expand-CloudRunTemplate {
    <#
    .SYNOPSIS
        Sustituye ${NOMBRE} en la plantilla. Falla si queda alguno sin valor.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][hashtable]$Values)

    $missing = [System.Collections.Generic.SortedSet[string]]::new()
    $expand = {
        param($m)
        $name = $m.Groups[1].Value
        if ($Values.ContainsKey($name) -and "$($Values[$name])" -ne '') { return [string]$Values[$name] }
        [void]$missing.Add($name)
        return $m.Value
    }
    # Las líneas de comentario se dejan como están: pueden nombrar un ${VALOR} para
    # explicarlo sin que eso lo vuelva obligatorio.
    $lines = foreach ($line in ($Template -split "`n")) {
        if ($line -match '^\s*#') { $line }
        else { [regex]::Replace($line, '\$\{([A-Za-z_][A-Za-z0-9_]*)\}', $expand) }
    }
    $result = $lines -join "`n"
    if ($missing.Count -gt 0) {
        throw "La plantilla del servicio usa valores que el env file no define: $($missing -join ', ')."
    }
    return $result
}

function Get-CloudRunRevisionName {
    <#
    .SYNOPSIS
        Nombre de la revisión: servicio, versión, commit y huella de la configuración.
    .DESCRIPTION
        La huella se calcula sobre el YAML generado sin imagen ni nombre de revisión, así
        que cambia cuando cambia una variable o la versión de un secreto aunque el código
        sea el mismo. El commit cubre el código. Se conoce sin construir la imagen, de
        modo que -Plan y -Apply nombran igual a la misma revisión.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Service,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$ShortSha,
        [Parameter(Mandatory)][string]$ConfigYaml,
        # Huella de lo que no está en commit (Get-CloudRunDirtyFingerprint). Con el árbol
        # limpio va vacía y el nombre es el mismo de siempre.
        [string]$DirtyFingerprint
    )
    $text = $ConfigYaml -replace "`r`n", "`n"
    if ($DirtyFingerprint) { $text += "`n# sin commit: $DirtyFingerprint" }
    $bytes = [Text.Encoding]::UTF8.GetBytes($text)
    $hash  = ([BitConverter]::ToString([Security.Cryptography.SHA256]::HashData($bytes)) -replace '-', '').Substring(0, 6).ToLower()
    $name  = ("$Service-v$Version-$ShortSha-$hash").ToLower() -replace '[^a-z0-9-]', '-'
    if ($name.Length -gt 63) {
        throw "El nombre de revisión '$name' supera los 63 caracteres que admite Cloud Run."
    }
    return $name
}

function Get-CloudRunDirtyFingerprint {
    <#
    .SYNOPSIS
        Huella del contenido sin commit de una carpeta: cambios sobre HEAD y archivos sin seguimiento.
    .DESCRIPTION
        Con -AllowDirty el commit no cubre el código que se despliega. Esta huella entra
        en el nombre de la revisión, para que cada contenido distinto dé una revisión
        distinta y el mismo contenido dé la misma. Mismo alcance que la comprobación de
        árbol limpio: el subárbol de -Path.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $parts = @()
        $diff  = & git -C $Path diff HEAD --binary --no-color -- . 2>$null
        $parts += ($diff -join "`n")
        $untracked = @(& git -C $Path ls-files --others --exclude-standard -- . 2>$null) | Sort-Object
        foreach ($file in $untracked) {
            $full = Join-Path $Path $file
            $hash = if (Test-Path -LiteralPath $full -PathType Leaf) { (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash } else { '' }
            $parts += "$file $hash"
        }
        $bytes = [Text.Encoding]::UTF8.GetBytes(($parts -join "`n"))
        return ([BitConverter]::ToString($sha256.ComputeHash($bytes)) -replace '-', '').ToLower()
    }
    finally { $sha256.Dispose() }
}

function Invoke-CloudRunGcloud {
    <#
    .SYNOPSIS
        Ejecuta gcloud suplantando la cuenta de despliegue. Devuelve salida y código.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Target,
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$NoProject
    )
    $all = $Arguments + @("--impersonate-service-account=$($Target.ServiceAccount)", '--quiet')
    if (-not $NoProject) { $all += "--project=$($Target.Project)" }
    # stderr va a un archivo: trae avisos que no son errores y no debe mezclarse con la
    # salida que se interpreta. La orden se ejecuta una sola vez.
    $errFile = [IO.Path]::GetTempFileName()
    try {
        $stdout = & gcloud @all 2>$errFile
        $code = $LASTEXITCODE
        if ($code -ne 0) {
            $detail = (Get-Content -LiteralPath $errFile | Where-Object { $_ -notmatch 'impersonation|FutureWarning|warnings\.warn' }) -join "`n"
            return [pscustomobject]@{ Output = @($stdout); ExitCode = $code; Error = $detail }
        }
    }
    finally { Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue }
    return [pscustomobject]@{ Output = @($stdout); ExitCode = 0; Error = '' }
}

function Get-CloudRunService {
    <#
    .SYNOPSIS
        Estado vivo del servicio, o $null si todavía no existe.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Target, [Parameter(Mandatory)][string]$Service)

    $r = Invoke-CloudRunGcloud -Target $Target -Arguments @(
        'run', 'services', 'describe', $Service, "--region=$($Target.Region)", '--format=json')
    if ($r.ExitCode -ne 0) {
        if ($r.Error -match 'Cannot find service|could not be found|NOT_FOUND') { return $null }
        throw "No se pudo consultar el servicio '$Service':`n$($r.Error)"
    }
    return (($r.Output -join "`n") | ConvertFrom-Json -AsHashtable)
}

function Get-CloudRunTraffic {
    <#
    .SYNOPSIS
        Reparto de tráfico vivo como lista de @{ Revision; Percent; Tag; Url }.
    #>
    [CmdletBinding()]
    param($Service)
    if (-not $Service) { return @() }
    $live = @($Service.status.traffic)
    return @($live | Where-Object { $_ } | ForEach-Object {
            @{ Revision = $_.revisionName; Percent = [int]($_.percent ?? 0); Tag = $_.tag; Url = $_.url }
        })
}

function ConvertTo-CloudRunTrafficYaml {
    <#
    .SYNOPSIS
        Bloque `traffic` para desplegar una candidata sin moverle tráfico.
    .DESCRIPTION
        Conserva el reparto vivo tal como está y agrega la candidata con 0 % y su
        etiqueta. En el primer despliegue no hay a quién dejarle el tráfico: la
        revisión nueva recibe el 100 %. Las etiquetas que no son del cmdlet (por
        ejemplo `beta` o `qa`, que dan URLs estables) se conservan en su revisión.
    #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][hashtable[]]$Live, [Parameter(Mandatory)][string]$Candidate)

    $serving = @($Live | Where-Object { $_.Percent -gt 0 -and $_.Revision -ne $Candidate })
    # `services replace` reescribe el bloque entero: lo que no se escriba aquí, se pierde.
    $foreign = @()
    foreach ($t in @($Live | Where-Object { $_.Tag -and $_.Tag -notin $script:CloudRunCandidateTag, $script:CloudRunPreviousTag })) {
        $foreign += "    - revisionName: $($t.Revision)", '      percent: 0', "      tag: $($t.Tag)"
    }
    $lines = @('  traffic:')
    if ($serving.Count -eq 0) {
        $lines += "    - revisionName: $Candidate", '      percent: 100', "      tag: $($script:CloudRunCandidateTag)"
        return (($lines + $foreign) -join "`n")
    }
    foreach ($t in $serving) {
        $lines += "    - revisionName: $($t.Revision)", "      percent: $($t.Percent)"
    }
    # La marca de rollback se conserva aunque su revisión ya no reciba tráfico.
    $previous = @($Live | Where-Object { $_.Tag -eq $script:CloudRunPreviousTag -and $_.Revision -ne $Candidate }) | Select-Object -First 1
    if ($previous) {
        $lines += "    - revisionName: $($previous.Revision)", '      percent: 0', "      tag: $($script:CloudRunPreviousTag)"
    }
    # El reparto vivo puede no sumar 100 si la candidata ya tenía una parte: se completa
    # sobre la primera revisión para que el YAML sea válido sin tocar a la candidata.
    $sum = ($serving | ForEach-Object { $_.Percent } | Measure-Object -Sum).Sum
    $own = [int](@($Live | Where-Object { $_.Revision -eq $Candidate } | ForEach-Object { $_.Percent } | Measure-Object -Sum).Sum)
    $lines += "    - revisionName: $Candidate", "      percent: $own", "      tag: $($script:CloudRunCandidateTag)"
    if (($sum + $own) -ne 100) {
        throw "El reparto de tráfico vivo no suma 100 % ($($sum + $own) %). Revise el servicio antes de desplegar."
    }
    return (($lines + $foreign) -join "`n")
}

function Get-CloudRunIdentityToken {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Target, [Parameter(Mandatory)][string]$Audience)
    $token = & gcloud auth print-identity-token "--impersonate-service-account=$($Target.ServiceAccount)" "--audiences=$Audience" 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $token) {
        throw "No se pudo obtener un token de identidad de '$($Target.ServiceAccount)' para verificar la revisión."
    }
    return ($token | Out-String).Trim()
}

function ConvertFrom-CloudRunResponseContent {
    <#
    .SYNOPSIS
        Devuelve como texto el cuerpo de una respuesta HTTP.
    .DESCRIPTION
        Invoke-WebRequest entrega `Content` como byte[] cuando el tipo de contenido no es
        de texto conocido (por ejemplo `application/health+json`). Se decodifica como UTF-8.
    #>
    param($Content)
    if ($null -eq $Content) { return '' }
    if ($Content -is [byte[]]) { return [Text.Encoding]::UTF8.GetString($Content) }
    return [string]$Content
}

function Test-CloudRunRevision {
    <#
    .SYNOPSIS
        Verifica una revisión por su URL: cada ruta de `verify` debe responder 2xx.
    .OUTPUTS
        string[] con los fallos (vacío si verifica).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Target,
        [Parameter(Mandatory)][string]$BaseUrl,
        # Cloud Run valida el token contra la URL principal del servicio, también
        # cuando la petición entra por la URL de una etiqueta.
        [Parameter(Mandatory)][string]$Audience,
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Revision,
        $Checks
    )

    $checks = @($Checks | Where-Object { $_ })
    if ($checks.Count -eq 0) { $checks = @(@{ path = '/' }) }
    $headers = @{ Authorization = "Bearer $(Get-CloudRunIdentityToken -Target $Target -Audience $Audience)" }
    $failures = @()

    foreach ($check in $checks) {
        $url = $BaseUrl.TrimEnd('/') + $check.path
        $ok = $false
        $why = ''
        # Una revisión recién creada arranca en frío: se le da margen antes de fallar.
        foreach ($attempt in 1..4) {
            try {
                $response = Invoke-WebRequest -Uri $url -Headers $headers -TimeoutSec 20 -SkipHttpErrorCheck
                if ($response.StatusCode -ge 200 -and $response.StatusCode -lt 300) {
                    if ($check.version) {
                        $body = ConvertFrom-CloudRunResponseContent -Content $response.Content | ConvertFrom-Json -ErrorAction Stop
                        if ($body.version -ne $Version) { $why = "responde la versión '$($body.version)', se esperaba '$Version'" }
                        elseif ($body.revision -and $body.revision -ne $Revision) { $why = "responde la revisión '$($body.revision)', se esperaba '$Revision'" }
                        else { $ok = $true }
                    }
                    else { $ok = $true }
                    break
                }
                $why = "HTTP $($response.StatusCode)"
                $detail = (ConvertFrom-CloudRunResponseContent -Content $response.Content)
                if ($detail) { $why += ': ' + $detail.Substring(0, [Math]::Min(300, $detail.Length)) }
            }
            catch { $why = $_.Exception.Message }
            Start-Sleep -Seconds 5
        }
        $mark = if ($ok) { '✓' } else { '✗' }
        Write-Host "  $mark $($check.path)$(if (-not $ok) { ": $why" })" -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
        if (-not $ok) { $failures += "$($check.path): $why" }
    }
    return $failures
}
