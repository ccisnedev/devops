# FirebaseHostingHelpers.ps1
# Soporte de Publish-FirebaseHosting (ADR 0021): destino desde el env file, lectura de
# firebase.json y .firebaserc, versión publicada en el canal live, identidad de la CLI de
# Firebase y verificación del sitio.
#
# Las llamadas a herramientas externas (gcloud, flutter, firebase, HTTP) pasan por funciones
# propias para que las pruebas las simulen sin tener las herramientas instaladas.

# Claves del env file que dicen dónde se publica. No son dart-defines: no llegan al binario.
$script:FirebaseDeployKeys = @('GCP_PROJECT', 'DEPLOY_SERVICE_ACCOUNT', 'FIREBASE_HOSTING_TARGET')

# Prefijo del mensaje de la release que deja -Apply. -Plan lo lee para saber qué está publicado.
$script:FirebaseMarkerPrefix = 'macss-devops'

# Carpeta que produce `flutter build web` y que firebase.json debe publicar.
$script:FirebaseFlutterWebOutput = 'build/web'

$script:FirebaseHostingApi = 'https://firebasehosting.googleapis.com/v1beta1'

function Find-MacssTool {
    <#
    .SYNOPSIS
        $true si la herramienta está en el PATH.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Name)
    return [bool](Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue)
}

function Assert-FirebaseHostingTools {
    <#
    .SYNOPSIS
        Falla nombrando las herramientas que faltan (flutter, firebase, gcloud).
    #>
    [CmdletBinding()]
    param([string[]]$Names = @('flutter', 'firebase', 'gcloud'))

    $missing = @($Names | Where-Object { -not (Find-MacssTool -Name $_) })
    if ($missing.Count -gt 0) {
        throw "Falta en el PATH: $($missing -join ', '). Publish-FirebaseHosting necesita flutter, firebase y gcloud."
    }
}

function Resolve-FirebaseHostingTarget {
    <#
    .SYNOPSIS
        Destino de la publicación según el env file.
    .DESCRIPTION
        GCP_PROJECT y FIREBASE_HOSTING_TARGET son obligatorias. DEPLOY_SERVICE_ACCOUNT es
        opcional: si está, toda llamada a Google Cloud y la CLI de Firebase la suplantan; si
        no, se usa la identidad actual (la sesión de gcloud o la identidad federada de CI).
        Los mensajes nombran las claves, nunca sus valores.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$EnvVars, [Parameter(Mandatory)][string]$EnvFile)

    foreach ($key in 'GCP_PROJECT', 'FIREBASE_HOSTING_TARGET') {
        if (-not "$($EnvVars[$key])".Trim()) { throw "'$EnvFile' no define $key." }
    }
    $account = "$($EnvVars['DEPLOY_SERVICE_ACCOUNT'])".Trim()
    return @{
        Project        = "$($EnvVars['GCP_PROJECT'])".Trim()
        Target         = "$($EnvVars['FIREBASE_HOSTING_TARGET'])".Trim()
        ServiceAccount = if ($account) { $account } else { $null }
    }
}

function Read-FirebaseHostingConfig {
    <#
    .SYNOPSIS
        Busca en firebase.json la entrada de Hosting del target y resuelve su sitio.
    .DESCRIPTION
        FIREBASE_HOSTING_TARGET nombra una entrada de `hosting` en firebase.json, por su
        `target` o por su `site` (lo mismo que acepta `firebase deploy --only hosting:<x>`).
        Con `target`, el sitio sale de .firebaserc para el proyecto del env file y debe ser
        uno solo: si el target apuntara a varios, `--only` los publicaría todos.
        La entrada debe publicar build/web, que es lo que compila el cmdlet. No modifica
        ningún archivo.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string]$Project,
        [string]$Path = '.'
    )

    $firebaseJson = Join-Path $Path 'firebase.json'
    $firebaserc   = Join-Path $Path '.firebaserc'
    foreach ($f in (Join-Path $Path 'pubspec.yaml'), $firebaseJson, $firebaserc) {
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) {
            throw "No se encontró '$(Split-Path -Leaf $f)'. Publish-FirebaseHosting se ejecuta desde la carpeta del proyecto Flutter."
        }
    }
    try { $config = Get-Content -LiteralPath $firebaseJson -Raw | ConvertFrom-Json -AsHashtable }
    catch { throw "firebase.json no es JSON válido: $($_.Exception.Message)" }
    if (-not $config -or -not $config.ContainsKey('hosting')) { throw "firebase.json no declara 'hosting'." }

    $entries = @($config.hosting)
    $entry = @($entries | Where-Object { $_.target -eq $Target -or $_.site -eq $Target }) | Select-Object -First 1
    if (-not $entry) {
        throw "firebase.json no tiene una entrada de 'hosting' con target o site '$Target' (FIREBASE_HOSTING_TARGET)."
    }

    $site = $null
    if ($entry.site) { $site = $entry.site }
    else {
        try { $rc = Get-Content -LiteralPath $firebaserc -Raw | ConvertFrom-Json -AsHashtable }
        catch { throw ".firebaserc no es JSON válido: $($_.Exception.Message)" }
        $sites = @()
        if ($rc -and $rc.targets -and $rc.targets[$Project] -and $rc.targets[$Project].hosting) {
            $sites = @($rc.targets[$Project].hosting[$Target] | Where-Object { $_ })
        }
        if ($sites.Count -eq 0) {
            throw ".firebaserc no asocia el target de Hosting '$Target' a ningún sitio en el proyecto del env file. Use: firebase target:apply hosting $Target <sitio> --project <proyecto>"
        }
        if ($sites.Count -gt 1) {
            throw ".firebaserc asocia el target '$Target' a $($sites.Count) sitios. Publish-FirebaseHosting publica un solo sitio por target."
        }
        $site = $sites[0]
    }

    $public = "$($entry.public)".Trim()
    if (-not $public) { throw "La entrada de Hosting '$Target' de firebase.json no declara 'public'." }
    $normalized = ($public -replace '\\', '/').TrimStart('.', '/').TrimEnd('/')
    if ($normalized -ne $script:FirebaseFlutterWebOutput) {
        throw "La entrada de Hosting '$Target' publica '$public'. Debe publicar '$($script:FirebaseFlutterWebOutput)', que es lo que produce flutter build web."
    }

    return @{
        Target = $Target
        Site   = $site
        Public = $public
        Only   = "hosting:$Target"
    }
}

function Get-FirebaseHostingDefines {
    <#
    .SYNOPSIS
        Dart-defines del build: los del env file (ADR 0018) sin las claves de despliegue.
    .DESCRIPTION
        GCP_PROJECT, DEPLOY_SERVICE_ACCOUNT y FIREBASE_HOSTING_TARGET dicen dónde se publica,
        no cómo se comporta la app: no entran al JavaScript publicado.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Defines)

    $result = [ordered]@{}
    foreach ($k in $Defines.Keys) {
        if ($k -notin $script:FirebaseDeployKeys) { $result[$k] = $Defines[$k] }
    }
    return $result
}

function Get-FirebaseHostingConfigHash {
    <#
    .SYNOPSIS
        Huella de seis caracteres de los dart-defines (nombres y valores, por nombre).
    .DESCRIPTION
        Entra en la marca de la release: si cambia un valor del env file con el mismo commit,
        el plan no dice "sin cambios". Es un hash, no revela los valores.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.IDictionary]$Defines)

    $lines = foreach ($k in ($Defines.Keys | Sort-Object)) { "$k=$($Defines[$k])" }
    $bytes = [Text.Encoding]::UTF8.GetBytes((@($lines) -join "`n"))
    return ([BitConverter]::ToString([Security.Cryptography.SHA256]::HashData($bytes)) -replace '-', '').Substring(0, 6).ToLower()
}

function New-FirebaseHostingMarker {
    <#
    .SYNOPSIS
        Mensaje de la release: versión, commit y huella de la configuración.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Commit,
        [Parameter(Mandatory)][string]$Config
    )
    return "$($script:FirebaseMarkerPrefix) version=$Version commit=$Commit config=$Config"
}

function ConvertFrom-FirebaseHostingMarker {
    <#
    .SYNOPSIS
        Lee la marca de un mensaje de release. $null si el mensaje no la tiene.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Message)

    if (-not $Message) { return $null }
    $pattern = '(?:^|\s)' + [regex]::Escape($script:FirebaseMarkerPrefix) + '\s+version=(\S+)\s+commit=(\S+)\s+config=([0-9a-f]+)(?:\s|$)'
    if ($Message -notmatch $pattern) { return $null }
    return @{ Version = $Matches[1]; Commit = $Matches[2]; Config = $Matches[3] }
}

function Get-FirebaseLocalCommit {
    <#
    .SYNOPSIS
        Commit corto de HEAD; con cambios sin commit, `<sha>-dirty-<huella>`.
    .DESCRIPTION
        Mismo criterio que Publish-CloudRun: con el árbol sucio el commit no dice qué código
        se publica, así que la huella del contenido sin commit (Get-CloudRunDirtyFingerprint)
        entra en la marca y cada cambio distinto se reconoce como distinto.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][bool]$Clean)

    $sha = (& git -C $Path rev-parse --short=7 HEAD 2>$null | Out-String).Trim()
    if (-not $sha) { throw 'Publish-FirebaseHosting necesita un repositorio git con al menos un commit.' }
    if ($Clean) { return $sha }
    $fingerprint = Get-CloudRunDirtyFingerprint -Path $Path
    return "$sha-dirty-$($fingerprint.Substring(0, 8))"
}

function Get-FirebaseAccessToken {
    <#
    .SYNOPSIS
        Token de acceso de gcloud para la API de Hosting, suplantando la cuenta si hay una.
    .DESCRIPTION
        El token nunca se imprime: solo viaja en la cabecera Authorization.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$ServiceAccount)

    $arguments = @('auth', 'print-access-token')
    if ($ServiceAccount) { $arguments += "--impersonate-service-account=$ServiceAccount" }
    $token = Invoke-FirebaseGcloud -Arguments $arguments
    if (-not $token) {
        $who = if ($ServiceAccount) { 'la cuenta DEPLOY_SERVICE_ACCOUNT' } else { 'la sesión actual de gcloud' }
        throw "No se pudo obtener un token de acceso de $who. Revise 'gcloud auth list' y el permiso de suplantación (roles/iam.serviceAccountTokenCreator)."
    }
    return $token
}

function Invoke-FirebaseGcloud {
    <#
    .SYNOPSIS
        Ejecuta gcloud y devuelve su salida recortada, o $null si falla. No muestra la salida.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Arguments)
    $out = & gcloud @Arguments 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return ($out | Out-String).Trim()
}

function Invoke-FirebaseHttp {
    <#
    .SYNOPSIS
        GET HTTP que no lanza por el código de estado. Devuelve @{ StatusCode; Content }.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Uri, [hashtable]$Headers = @{})
    try {
        $r = Invoke-WebRequest -Uri $Uri -Headers $Headers -TimeoutSec 20 -SkipHttpErrorCheck -MaximumRedirection 5
        return @{ StatusCode = [int]$r.StatusCode; Content = (ConvertFrom-CloudRunResponseContent -Content $r.Content) }
    }
    catch { return @{ StatusCode = 0; Content = $_.Exception.Message } }
}

function Get-FirebaseHostingChannel {
    <#
    .SYNOPSIS
        Canal live del sitio, de la API REST de Hosting (projects.sites.channels.get).
    .DESCRIPTION
        Sin DEPLOY_SERVICE_ACCOUNT el token es de una persona o de una identidad federada, y
        se declara el proyecto del env file como proyecto de cuota (x-goog-user-project).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Site,
        [Parameter(Mandatory)][string]$Token,
        [string]$ServiceAccount
    )

    $headers = @{ Authorization = "Bearer $Token" }
    if (-not $ServiceAccount) { $headers['x-goog-user-project'] = $Project }
    $uri = "$($script:FirebaseHostingApi)/projects/$Project/sites/$Site/channels/live"
    $r = Invoke-FirebaseHttp -Uri $uri -Headers $headers
    switch ($r.StatusCode) {
        200 { return ($r.Content | ConvertFrom-Json -AsHashtable) }
        404 { throw "El sitio de Hosting '$Site' no existe en el proyecto (o no tiene canal live). Crear sitios no es parte del despliegue." }
        { $_ -in 401, 403 } { throw "Sin permiso para leer el sitio '$Site' (HTTP $($r.StatusCode)). La identidad que despliega necesita roles/firebasehosting.admin." }
        default {
            $detail = "$($r.Content)"
            if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) }
            throw "No se pudo consultar el sitio '$Site' en la API de Hosting (HTTP $($r.StatusCode)): $detail"
        }
    }
}

function Get-FirebaseSiteVersion {
    <#
    .SYNOPSIS
        Campo `version` del version.json que Flutter deja en el sitio, o $null.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Url)

    $r = Invoke-FirebaseHttp -Uri ("$($Url.TrimEnd('/'))/version.json?cachebuster=" + [DateTime]::UtcNow.Ticks) -Headers @{ 'Cache-Control' = 'no-cache' }
    if ($r.StatusCode -ne 200) { return $null }
    try { $v = ($r.Content | ConvertFrom-Json -ErrorAction Stop).version } catch { return $null }
    if ($v) { return [string]$v }
    return $null
}

function ConvertFrom-FirebaseHostingChannel {
    <#
    .SYNOPSIS
        Lo publicado hoy en live: URL, versión de Hosting, y versión y commit de la marca.
    .DESCRIPTION
        La fuente principal es la marca que -Apply deja en el mensaje de la release. Si la
        release no la tiene (se publicó por otro medio), la versión sale del version.json del
        sitio y el commit queda desconocido. Sin release: nada conocido, sin error.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Site,
        $Channel,
        [scriptblock]$ReadSiteVersion
    )

    $url = if ($Channel -and $Channel.url) { [string]$Channel.url } else { "https://$Site.web.app" }
    $live = @{ Url = $url; VersionId = $null; Version = $null; Commit = $null; Config = $null; Source = $null }
    $release = if ($Channel) { $Channel.release } else { $null }
    if (-not $release) { return $live }

    if ($release.version -and $release.version.name) { $live.VersionId = ([string]$release.version.name -split '/')[-1] }
    $marker = ConvertFrom-FirebaseHostingMarker -Message ([string]$release.message)
    if ($marker) {
        $live.Version = $marker.Version
        $live.Commit  = $marker.Commit
        $live.Config  = $marker.Config
        $live.Source  = 'release'
        return $live
    }
    if ($ReadSiteVersion) {
        $v = & $ReadSiteVersion $url
        if ($v) { $live.Version = $v; $live.Source = 'version.json' }
    }
    return $live
}

function Get-FirebaseHostingDecision {
    <#
    .SYNOPSIS
        'nada' si lo publicado es la misma versión, el mismo commit y los mismos dart-defines.
    .OUTPUTS
        @{ Action = 'nada' | 'publicar'; Reason = string }
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Local, [Parameter(Mandatory)][hashtable]$Live)

    if (-not $Live.Version) { return @{ Action = 'publicar'; Reason = 'no hay versión publicada conocida' } }
    if ($Live.Version -ne $Local.Version) { return @{ Action = 'publicar'; Reason = "versión $($Live.Version) -> $($Local.Version)" } }
    if (-not $Live.Commit) { return @{ Action = 'publicar'; Reason = 'misma versión, pero no se sabe qué commit está publicado' } }
    if ($Live.Commit -ne $Local.Commit) { return @{ Action = 'publicar'; Reason = "misma versión, otro commit ($($Live.Commit) -> $($Local.Commit))" } }
    if ($Live.Config -ne $Local.Config) { return @{ Action = 'publicar'; Reason = 'misma versión y commit, otros dart-defines' } }
    return @{ Action = 'nada'; Reason = 'la versión, el commit y los dart-defines ya están publicados' }
}

function Get-FlutterWebBuildArguments {
    <#
    .SYNOPSIS
        Argumentos de `flutter build web` en modo release, con los dart-defines por archivo.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([string]$DefineFile)
    $arguments = @('build', 'web', '--release')
    if ($DefineFile) { $arguments += "--dart-define-from-file=$DefineFile" }
    return $arguments
}

function Get-FirebaseDeployArguments {
    <#
    .SYNOPSIS
        Argumentos de `firebase deploy`: solo el target, en el proyecto del env file, con la marca.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$Only,
        [Parameter(Mandatory)][string]$Project,
        [Parameter(Mandatory)][string]$Message
    )
    return @('deploy', '--only', $Only, '--project', $Project, '--message', $Message, '--non-interactive')
}

function Invoke-FlutterProcess {
    <#
    .SYNOPSIS
        Ejecuta flutter y devuelve @{ ExitCode; Output }. La salida va a -Verbose.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Arguments)
    $out = @(& flutter @Arguments 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
    $out | ForEach-Object { Write-Verbose $_ }
    return @{ ExitCode = $code; Output = $out }
}

function Resolve-FirebaseAdcSource {
    <#
    .SYNOPSIS
        Archivo de Application Default Credentials que usará la CLI de Firebase.
    .DESCRIPTION
        El mismo orden que google-auth-library: GOOGLE_APPLICATION_CREDENTIALS y después el
        archivo conocido de gcloud (%APPDATA%\gcloud en Windows, ~/.config/gcloud en otros).
        En CI, google-github-actions/auth deja GOOGLE_APPLICATION_CREDENTIALS; a mano, lo crea
        `gcloud auth application-default login`.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $explicit = $env:GOOGLE_APPLICATION_CREDENTIALS
    if ($explicit) {
        if (-not (Test-Path -LiteralPath $explicit -PathType Leaf)) {
            throw "GOOGLE_APPLICATION_CREDENTIALS apunta a un archivo que no existe."
        }
        return $explicit
    }
    $base = if ($IsWindows -or $env:OS -eq 'Windows_NT') { $env:APPDATA } elseif ($HOME) { Join-Path $HOME '.config' } else { $null }
    if ($base) {
        $wellKnown = Join-Path (Join-Path $base 'gcloud') 'application_default_credentials.json'
        if (Test-Path -LiteralPath $wellKnown -PathType Leaf) { return $wellKnown }
    }
    throw ('La CLI de Firebase usa Application Default Credentials y no hay ninguna. ' +
        "A mano: 'gcloud auth application-default login'. En CI: google-github-actions/auth, que deja GOOGLE_APPLICATION_CREDENTIALS.")
}

function New-FirebaseCliCredentials {
    <#
    .SYNOPSIS
        Credenciales para la CLI de Firebase: las ADC tal cual o envueltas en una suplantación.
    .DESCRIPTION
        Sin cuenta de servicio, la CLI usa las ADC del operador o del job. Con cuenta, se
        escribe en -Directory un archivo `impersonated_service_account` cuyas credenciales de
        origen son las ADC: la CLI (google-auth-library) pide a IAM Credentials un token de
        la cuenta, igual que gcloud con --impersonate-service-account. Si las ADC ya suplantan
        esa misma cuenta, se usan sin envolver. Devuelve la ruta para GOOGLE_APPLICATION_CREDENTIALS.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$Directory,
        [string]$ServiceAccount
    )

    if (-not $ServiceAccount) { return $SourcePath }
    try { $source = Get-Content -LiteralPath $SourcePath -Raw | ConvertFrom-Json -AsHashtable }
    catch { throw "Las Application Default Credentials no son JSON válido: $($_.Exception.Message)" }
    if ("$($source.service_account_impersonation_url)" -match '/serviceAccounts/([^/:]+):generateAccessToken$' -and $Matches[1] -eq $ServiceAccount) {
        return $SourcePath
    }
    $wrapper = [ordered]@{
        type                              = 'impersonated_service_account'
        service_account_impersonation_url = "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/${ServiceAccount}:generateAccessToken"
        delegates                         = @()
        source_credentials                = $source
    }
    $path = Join-Path $Directory 'adc.json'
    [IO.File]::WriteAllText($path, ($wrapper | ConvertTo-Json -Depth 20), [Text.UTF8Encoding]::new($false))
    return $path
}

function New-FirebaseWorkDirectory {
    <#
    .SYNOPSIS
        Carpeta temporal solo del usuario para las credenciales y la configuración de la CLI.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $dir = Join-Path ([IO.Path]::GetTempPath()) ('macss-firebase-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $dir | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dir 'config') | Out-Null
    if (-not ($IsWindows -or $env:OS -eq 'Windows_NT')) { & chmod 700 $dir 2>$null }
    return $dir
}

function Invoke-FirebaseCli {
    <#
    .SYNOPSIS
        Ejecuta firebase con las credenciales indicadas y sin la sesión de `firebase login`.
    .DESCRIPTION
        La CLI prefiere --token, FIREBASE_TOKEN y la sesión de `firebase login` antes que las
        ADC. Para que la identidad sea la del env file en todas las máquinas, el proceso corre
        sin FIREBASE_TOKEN, con GOOGLE_APPLICATION_CREDENTIALS apuntando a -Credentials y con
        XDG_CONFIG_HOME en una carpeta vacía (ahí busca la CLI la sesión guardada). El entorno
        del proceso se restaura al terminar.
    .OUTPUTS
        @{ ExitCode; Output }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][string]$Credentials,
        [Parameter(Mandatory)][string]$ConfigHome
    )

    $names = 'GOOGLE_APPLICATION_CREDENTIALS', 'XDG_CONFIG_HOME', 'FIREBASE_TOKEN'
    $saved = @{}
    foreach ($n in $names) { $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }
    # Set-Item/Remove-Item y no [Environment]::SetEnvironmentVariable: PowerShell convierte
    # $null en '' al llamar al método y la variable quedaría definida y vacía.
    $setEnv = {
        param($Name, $Value)
        if ($null -eq $Value) { Remove-Item -LiteralPath "Env:$Name" -ErrorAction SilentlyContinue }
        else { Set-Item -LiteralPath "Env:$Name" -Value $Value }
    }
    try {
        & $setEnv 'GOOGLE_APPLICATION_CREDENTIALS' $Credentials
        & $setEnv 'XDG_CONFIG_HOME' $ConfigHome
        & $setEnv 'FIREBASE_TOKEN' $null
        return (Invoke-FirebaseProcess -Arguments $Arguments)
    }
    finally {
        foreach ($n in $names) { & $setEnv $n $saved[$n] }
    }
}

function Invoke-FirebaseProcess {
    <#
    .SYNOPSIS
        Ejecuta firebase, muestra su salida y devuelve @{ ExitCode; Output }.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Arguments)
    $out = @(& firebase @Arguments 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
    $out | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
    return @{ ExitCode = $code; Output = $out }
}

function Test-FirebaseHostingSite {
    <#
    .SYNOPSIS
        Verifica lo publicado: la release viva es la nueva, / responde 200 y version.json
        declara la versión.
    .OUTPUTS
        string[] con los fallos (vacío si verifica).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Url,
        # @{ Version; Commit; Config } de lo que se acaba de publicar.
        [Parameter(Mandatory)][hashtable]$Expected,
        [Parameter(Mandatory)][scriptblock]$ReadLive,
        [int]$Attempts = 4,
        [int]$DelaySeconds = 5
    )

    $Version = $Expected.Version
    $checks = @(
        @{ Name = 'release'; Test = {
                $live = & $ReadLive
                if ($live.Source -eq 'release' -and $live.Version -eq $Expected.Version -and
                    $live.Commit -eq $Expected.Commit -and $live.Config -eq $Expected.Config) { return '' }
                return "la release viva no es la recién publicada (versión '$($live.Version)', commit '$($live.Commit)')"
            }
        }
        @{ Name = '/'; Test = {
                $r = Invoke-FirebaseHttp -Uri "$($Url.TrimEnd('/'))/" -Headers @{ 'Cache-Control' = 'no-cache' }
                if ($r.StatusCode -eq 200) { return '' }
                return "HTTP $($r.StatusCode)"
            }
        }
        @{ Name = '/version.json'; Test = {
                $v = Get-FirebaseSiteVersion -Url $Url
                if ($v -eq $Version) { return '' }
                return "declara la versión '$v', se esperaba '$Version'"
            }
        }
    )

    $failures = @()
    foreach ($check in $checks) {
        $why = ''
        foreach ($attempt in 1..$Attempts) {
            $why = & $check.Test
            if (-not $why) { break }
            if ($attempt -lt $Attempts) { Start-Sleep -Seconds $DelaySeconds }
        }
        $ok = -not $why
        $mark = if ($ok) { '✓' } else { '✗' }
        Write-Host "  $mark $($check.Name)$(if (-not $ok) { ": $why" })" -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
        if (-not $ok) { $failures += "$($check.Name): $why" }
    }
    return $failures
}

function Get-FirebaseHostingRollbackHint {
    <#
    .SYNOPSIS
        Cómo volver a la versión que estaba publicada antes.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Site, [string]$VersionId)

    if (-not $VersionId) {
        return 'No había una versión publicada antes: no hay a cuál volver.'
    }
    return "Para volver a la versión anterior: firebase hosting:clone ${Site}@$VersionId ${Site}:live --project $Project " +
        '(o en la consola de Firebase, Hosting, historial de versiones, Restaurar).'
}
