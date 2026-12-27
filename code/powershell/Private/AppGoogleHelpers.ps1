# AppGoogleHelpers.ps1
# Soporte de Publish-AppGoogle (ADR 0028): destino desde el env file, versión de pubspec.yaml,
# paquete .aab, notas de la versión y llamadas a la Google Play Developer API v3.
#
# Todo lo que sale de la máquina pasa por dos funciones, Invoke-CloudRunGcloud (gcloud) e
# Invoke-AppGoogleHttp (HTTP), para que las pruebas lo simulen sin red ni credenciales.
#
# El archivo se mantiene legible para Windows PowerShell 5.1: con BOM y sin sintaxis de 7.

# Límite de las notas de una versión, por idioma, en caracteres Unicode (ayuda de Play Console).
$script:AppGoogleNotesLimit = 500

$script:AppGoogleApi = 'https://androidpublisher.googleapis.com'
$script:AppGoogleScope = 'https://www.googleapis.com/auth/androidpublisher'

# ── Lo local: env file, versión, paquete y notas ─────────────────────────────

function Resolve-AppGoogleTarget {
    <#
    .SYNOPSIS
        Destino de la publicación según el env file.
    .DESCRIPTION
        La pista no tiene valor por omisión: publicar en producción es siempre explícito.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$EnvVars, [Parameter(Mandatory)][string]$EnvFile)

    foreach ($key in 'DEPLOY_SERVICE_ACCOUNT', 'PLAY_PACKAGE_NAME', 'PLAY_TRACK') {
        if (-not "$($EnvVars[$key])".Trim()) { throw "'$EnvFile' no define $key." }
    }
    $package = "$($EnvVars['PLAY_PACKAGE_NAME'])".Trim()
    if ($package -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
        throw "PLAY_PACKAGE_NAME en '$EnvFile' no es un nombre de paquete de Android (por ejemplo, com.example.app)."
    }
    $status = "$($EnvVars['PLAY_RELEASE_STATUS'])".Trim()
    if (-not $status) { $status = 'completed' }
    if ($status -cnotin 'completed', 'draft') {
        throw "PLAY_RELEASE_STATUS='$status' en '$EnvFile' no es válido. Valores admitidos: completed (por omisión) o draft."
    }
    return @{
        ServiceAccount = "$($EnvVars['DEPLOY_SERVICE_ACCOUNT'])".Trim()
        PackageName    = $package
        Track          = "$($EnvVars['PLAY_TRACK'])".Trim()
        Status         = $status
        NotesDir       = "$($EnvVars['PLAY_RELEASE_NOTES_DIR'])".Trim()
    }
}

function Get-AppGoogleLocalVersion {
    <#
    .SYNOPSIS
        Versión declarada en pubspec.yaml: @{ Name = '1.4.2'; Code = 37 } para `version: 1.4.2+37`.
    .DESCRIPTION
        El número de compilación es el código de versión de Android, que identifica la versión
        en Google Play. Es obligatorio: sin él no se puede comprobar qué se subió.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $pubspec = Join-Path $Path 'pubspec.yaml'
    if (-not (Test-Path -LiteralPath $pubspec -PathType Leaf)) {
        throw "No se encontró 'pubspec.yaml'. Publish-AppGoogle se ejecuta desde la carpeta del proyecto Flutter."
    }
    $code = 0
    $raw = Get-Content -LiteralPath $pubspec -Raw
    if ($raw -match '(?m)^version:\s*["'']?([^\s"''#+]+)\+(\d+)["'']?\s*(#.*)?$' -and [int]::TryParse($Matches[2], [ref]$code) -and $code -gt 0) {
        return @{ Name = $Matches[1]; Code = $code }
    }
    throw "pubspec.yaml no declara una versión con número de compilación (se espera 'version: 1.4.2+37'). Ese número es el código de versión en Google Play."
}

function Get-AppGoogleBundle {
    <#
    .SYNOPSIS
        Ruta, tamaño y SHA-256 del Android App Bundle que se publica.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "No se encontró el paquete '$Path'. Publish-AppGoogle no compila: recibe un .aab ya compilado y firmado."
    }
    $file = Get-Item -LiteralPath $Path
    if ($file.Extension -ne '.aab') {
        throw "'$Path' no es un .aab. Google Play recibe el Android App Bundle, no un APK."
    }
    # Un .aab es un zip: se comprueba la firma del formato para no subir un archivo truncado
    # o una página de error guardada con ese nombre.
    $head = New-Object byte[] 2
    $stream = [IO.File]::OpenRead($file.FullName)
    try { $read = $stream.Read($head, 0, 2) } finally { $stream.Dispose() }
    if ($read -lt 2 -or $head[0] -ne 0x50 -or $head[1] -ne 0x4B) {
        throw "'$Path' no es un Android App Bundle: su contenido no es un zip."
    }
    return @{
        Path   = $file.FullName
        Size   = [long]$file.Length
        Sha256 = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
}

function Read-AppGoogleReleaseNotes {
    <#
    .SYNOPSIS
        Notas de la versión: un archivo <idioma>.txt por idioma, con etiqueta BCP 47.
    .DESCRIPTION
        El límite se cuenta en caracteres Unicode (un emoji es uno), como lo describe Play
        Console. Se comprueban todos los archivos antes de fallar, para corregirlos de una vez.
    .OUTPUTS
        Una entrada @{ Language; Text; Length } por idioma, ordenadas. Nada si no hay carpeta.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Path)

    if (-not $Path) { return }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        throw "PLAY_RELEASE_NOTES_DIR apunta a '$Path', que no existe."
    }
    $files = @(Get-ChildItem -LiteralPath $Path -Filter '*.txt' -File | Sort-Object Name)
    if ($files.Count -eq 0) {
        throw "PLAY_RELEASE_NOTES_DIR apunta a '$Path', que no tiene ningún archivo <idioma>.txt (por ejemplo, es-419.txt)."
    }

    $strictUtf8 = New-Object System.Text.UTF8Encoding $false, $true
    $notes = @()
    $problems = @()
    foreach ($file in $files) {
        if ($file.BaseName -notmatch '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$') {
            $problems += "$($file.Name): el nombre no es una etiqueta de idioma BCP 47 (por ejemplo, es-419.txt)"
            continue
        }
        try { $text = [IO.File]::ReadAllText($file.FullName, $strictUtf8) }
        catch { $problems += "$($file.Name): no está en UTF-8"; continue }
        $text = ($text -replace "`r`n?", "`n").Trim()
        if (-not $text) { $problems += "$($file.Name): está vacío"; continue }
        # Un carácter fuera del plano básico ocupa dos [char]: se descuenta el segundo.
        $length = $text.Length - @($text.ToCharArray() | Where-Object { [char]::IsLowSurrogate($_) }).Count
        if ($length -gt $script:AppGoogleNotesLimit) {
            $problems += "$($file.Name): $length caracteres, el máximo es $($script:AppGoogleNotesLimit)"
            continue
        }
        $notes += @{ Language = $file.BaseName; Text = $text; Length = $length }
    }
    if ($problems.Count -gt 0) {
        throw ("Las notas de la versión en '$Path' no se pueden enviar:`n  - " + ($problems -join "`n  - "))
    }
    return $notes
}

# ── Google: identidad, API y errores ─────────────────────────────────────────

function Get-AppGoogleAccessToken {
    <#
    .SYNOPSIS
        Token de acceso de la cuenta de despliegue, por suplantación y sin claves en disco.
    .DESCRIPTION
        El alcance es solo androidpublisher. El token nunca se imprime: viaja en la cabecera
        Authorization.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$ServiceAccount)

    $r = Invoke-CloudRunGcloud -Target @{ ServiceAccount = $ServiceAccount } -NoProject -Arguments @(
        'auth', 'print-access-token', "--scopes=$($script:AppGoogleScope)")
    $token = ($r.Output | Out-String).Trim()
    if ($r.ExitCode -ne 0 -or -not $token) {
        throw ("No se pudo obtener un token de acceso de la cuenta DEPLOY_SERVICE_ACCOUNT. Revise 'gcloud auth list' y que " +
            "su identidad tenga roles/iam.serviceAccountTokenCreator sobre esa cuenta.`n$($r.Error)").TrimEnd()
    }
    return $token
}

function Invoke-AppGoogleHttp {
    <#
    .SYNOPSIS
        Petición HTTP que no lanza por el código de estado: @{ StatusCode; Content; Headers }.
    .DESCRIPTION
        Usa HttpClient y no Invoke-WebRequest porque la subida reanudable responde 308 (Resume
        Incomplete), que Invoke-WebRequest trata como una redirección. StatusCode 0 significa
        que no hubo respuesta; Content lleva entonces el motivo.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [hashtable]$Headers = @{},
        [byte[]]$Body,
        [string]$ContentType,
        [int]$TimeoutSec = 60
    )

    if (-not $Body) { $Body = New-Object byte[] 0 }
    $client = $null; $request = $null; $response = $null
    try {
        Add-Type -AssemblyName System.Net.Http
        $handler = New-Object System.Net.Http.HttpClientHandler
        $handler.AllowAutoRedirect = $false
        $client = New-Object System.Net.Http.HttpClient $handler
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
        $request = New-Object System.Net.Http.HttpRequestMessage (New-Object System.Net.Http.HttpMethod $Method), $Uri
        if ($Method -notin 'GET', 'DELETE') {
            $request.Content = New-Object System.Net.Http.ByteArrayContent (, $Body)
            if ($ContentType) { [void]$request.Content.Headers.TryAddWithoutValidation('Content-Type', $ContentType) }
        }
        foreach ($name in $Headers.Keys) {
            if ($name -like 'Content-*') { [void]$request.Content.Headers.TryAddWithoutValidation($name, [string]$Headers[$name]) }
            else { [void]$request.Headers.TryAddWithoutValidation($name, [string]$Headers[$name]) }
        }
        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        $found = @{}
        foreach ($h in $response.Headers) { $found[$h.Key] = ($h.Value -join ',') }
        return @{
            StatusCode = [int]$response.StatusCode
            Content    = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            Headers    = $found
        }
    }
    catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        return @{ StatusCode = 0; Content = $inner.Message; Headers = @{} }
    }
    finally { foreach ($d in $response, $request, $client) { if ($d) { $d.Dispose() } } }
}

function Get-AppGoogleErrorMessage {
    <#
    .SYNOPSIS
        Mensaje para una respuesta de error: qué corregir y, al final, lo que respondió Google.
    .DESCRIPTION
        SERVICE_DISABLED y CHANGES_ALREADY_IN_REVIEW se reconocen por el `reason` documentado.
        Los demás casos no tienen un código propio y se reconocen por el texto del mensaje; si
        Google lo cambia, queda el mensaje general con el texto original.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][int]$StatusCode,
        [AllowNull()][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][string]$Action,
        [Parameter(Mandatory)][string]$Package
    )

    $detail = "$Content".Trim()
    if ($StatusCode -eq 0) { return "No hubo respuesta de la API de Google Play al ${Action}: $detail" }

    $info = $null
    try {
        $body = $Content | ConvertFrom-Json -ErrorAction Stop
        if ($body.error.message) { $detail = [string]$body.error.message }
        $info = @($body.error.details | Where-Object { $_.reason }) | Select-Object -First 1
    }
    catch { Write-Verbose 'El cuerpo del error no es JSON.' }
    if ($detail.Length -gt 600) { $detail = $detail.Substring(0, 600) }

    $hint = switch ($true) {
        ($info.reason -eq 'SERVICE_DISABLED') {
            $project = "$($info.metadata.consumer)" -replace '^projects/', ''
            if (-not $project) { $project = '<proyecto de DEPLOY_SERVICE_ACCOUNT>' }
            'La API de Google Play (Google Play Android Developer API) no está habilitada en el proyecto de la cuenta de servicio. ' +
            "Habilítela y espere unos minutos: gcloud services enable androidpublisher.googleapis.com --project=$project"
            break
        }
        ($info.reason -eq 'CHANGES_ALREADY_IN_REVIEW') {
            "Google Play ya tiene cambios en revisión de '$Package' y Publish-AppGoogle no cancela esa revisión. " +
            'Espere a que termine o cancélela en Play Console (Descripción general de la publicación), y repita -Apply.'
            break
        }
        ($detail -match 'changesNotSentForReview') {
            "Google no acepta enviar automáticamente a revisión los cambios de '$Package' (ocurre, por ejemplo, tras un rechazo). " +
            'Resuélvalo en Play Console y envíe esta versión a mano.'
            break
        }
        ($detail -match 'draft app') {
            "La app '$Package' nunca se ha publicado y Google solo le acepta versiones en borrador. " +
            'Use PLAY_RELEASE_STATUS=draft en el env file y complete la primera publicación en Play Console.'
            break
        }
        ($detail -match 'version code .*already been used') {
            'Google Play ya recibió antes un paquete con ese código de versión, aunque no esté en ninguna pista. ' +
            'Suba el número de compilación en pubspec.yaml, compile de nuevo y repita.'
            break
        }
        ($detail -match 'package not found|no application was found') {
            "Google Play no encuentra la app '$Package'. Revise PLAY_PACKAGE_NAME. Si la app es nueva, el primer paquete se sube " +
            'desde Play Console: la API solo conoce la app después de esa subida.'
            break
        }
        ($StatusCode -eq 401) { 'Google rechazó el token de acceso de DEPLOY_SERVICE_ACCOUNT (vencido o sin el alcance androidpublisher). Repita la orden.'; break }
        ($StatusCode -eq 403) {
            "La cuenta DEPLOY_SERVICE_ACCOUNT no tiene acceso a '$Package'. Invítela en Play Console, Usuarios y permisos, " +
            'con permiso para publicar en esa pista de la app.'
            break
        }
        default { 'La API de Google Play rechazó la petición.' }
    }
    return "$hint`n  Al ${Action}: HTTP $StatusCode, $detail"
}

function Invoke-AppGoogleApi {
    <#
    .SYNOPSIS
        Llama a la API sobre la app de la sesión y devuelve la respuesta. Lanza si no es 2xx.
    .PARAMETER Session
        @{ Package; Token }.
    .PARAMETER Path
        Ruta relativa a la app, con los segmentos variables ya codificados.
    .PARAMETER Action
        Qué se estaba haciendo, en infinitivo, para el mensaje de error.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Session,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Action,
        [hashtable]$Body,
        [int]$TimeoutSec = 60
    )

    $request = @{
        Method     = $Method
        Uri        = "$($script:AppGoogleApi)/androidpublisher/v3/applications/$($Session.Package)/$Path"
        Headers    = @{ Authorization = "Bearer $($Session.Token)" }
        TimeoutSec = $TimeoutSec
    }
    if ($Body) {
        $request.Body = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 10))
        $request.ContentType = 'application/json; charset=utf-8'
    }
    $r = Invoke-AppGoogleHttp @request
    if ($r.StatusCode -lt 200 -or $r.StatusCode -ge 300) {
        throw (Get-AppGoogleErrorMessage -StatusCode $r.StatusCode -Content $r.Content -Action $Action -Package $Session.Package)
    }
    if ($r.Content) { return ($r.Content | ConvertFrom-Json) }
}

# ── Pistas y decisión ────────────────────────────────────────────────────────

function ConvertFrom-AppGoogleTracks {
    <#
    .SYNOPSIS
        Pistas de edits.tracks.list como @{ Name; Releases = @{ Name; Status; Codes; Fraction }[] }.
    #>
    [CmdletBinding()]
    param([AllowNull()]$Response)

    foreach ($track in @($Response.tracks | Where-Object { $_ })) {
        $releases = @(foreach ($r in @($track.releases | Where-Object { $_ })) {
                @{
                    Name     = [string]$r.name
                    Status   = [string]$r.status
                    Codes    = @($r.versionCodes | Where-Object { $_ } | ForEach-Object { [long]$_ })
                    Fraction = $r.userFraction
                }
            })
        @{ Name = [string]$track.track; Releases = $releases }
    }
}

function Get-AppGoogleDecision {
    <#
    .SYNOPSIS
        Qué corresponde hacer con el código de versión según lo que ya hay en las pistas.
    .DESCRIPTION
        edits.tracks.list devuelve todas las pistas, también las vacías: una pista que no está
        en la lista no existe en la app.

        Google acepta asignar a una pista un código menor que el que ya tiene, así que el
        retroceso se detiene aquí. Solo cuenta la pista de destino, con cualquier estado: que
        producción tenga un código menor que una pista de prueba es lo normal.
    .OUTPUTS
        @{ Action = 'publicar' | 'nada' | 'detener'; Reason = string }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Tracks,
        [Parameter(Mandatory)][string]$Track,
        [Parameter(Mandatory)][long]$VersionCode,
        [Parameter(Mandatory)][string]$Status
    )

    $target = $Tracks | Where-Object { $_.Name -ceq $Track } | Select-Object -First 1
    if (-not $target) {
        $names = @($Tracks | ForEach-Object { $_.Name }) -join ', '
        return @{ Action = 'detener'; Reason = "la app no tiene una pista '$Track' (PLAY_TRACK). Pistas que informa Google Play: $names" }
    }
    $here = $target.Releases | Where-Object { $_.Codes -contains $VersionCode } | Select-Object -First 1
    if ($here) {
        $reason = "la pista '$Track' ya tiene el código de versión $VersionCode, en estado $($here.Status)"
        if ($here.Status -cne $Status) { $reason += ". PLAY_RELEASE_STATUS pide '$Status': ese cambio se hace en Play Console" }
        return @{ Action = 'nada'; Reason = $reason }
    }
    $highest = $null
    foreach ($r in $target.Releases) {
        foreach ($c in $r.Codes) { if (-not $highest -or $c -gt $highest.Code) { $highest = @{ Code = $c; Status = $r.Status } } }
    }
    if ($highest -and $highest.Code -gt $VersionCode) {
        return @{ Action = 'detener'; Reason = "la pista '$Track' ya tiene el código de versión $($highest.Code) ($($highest.Status)), mayor que el local, $VersionCode, y publicar lo reemplazaría por una versión anterior. Suba el número de compilación en pubspec.yaml y compile de nuevo" }
    }
    $elsewhere = @(foreach ($t in $Tracks) {
            foreach ($r in $t.Releases) { if ($r.Codes -contains $VersionCode) { "'$($t.Name)' ($($r.Status))" } }
        })
    if ($elsewhere.Count -gt 0) {
        return @{ Action = 'detener'; Reason = "el código de versión $VersionCode ya está en otra pista: $($elsewhere -join ', '). Publish-AppGoogle no promueve entre pistas; hágalo en Play Console" }
    }
    return @{ Action = 'publicar'; Reason = "el código de versión $VersionCode no está en ninguna pista" }
}

# ── Ediciones ────────────────────────────────────────────────────────────────

function New-AppGoogleEdit {
    <#
    .SYNOPSIS
        Abre una edición (una copia de trabajo de la app) y devuelve su identificador.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable]$Session)

    $edit = Invoke-AppGoogleApi -Session $Session -Method 'POST' -Path 'edits' -Body @{} -Action 'abrir una edición'
    if (-not $edit.id) { throw 'La API de Google Play no devolvió el identificador de la edición.' }
    return [string]$edit.id
}

function Remove-AppGoogleEdit {
    <#
    .SYNOPSIS
        Descarta una edición sin confirmar. Si no puede, avisa: no debe tapar el error original.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Session, [Parameter(Mandatory)][string]$EditId)

    try { $null = Invoke-AppGoogleApi -Session $Session -Method 'DELETE' -Path "edits/$EditId" -Action 'descartar la edición' }
    catch { Write-Warning "No se pudo descartar la edición (sin confirmar no cambia nada y vence sola): $($_.Exception.Message)" }
}

function Get-AppGoogleTracks {
    <#
    .SYNOPSIS
        Pistas de la app dentro de una edición ya abierta.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Session, [Parameter(Mandatory)][string]$EditId)

    $response = Invoke-AppGoogleApi -Session $Session -Method 'GET' -Path "edits/$EditId/tracks" -Action 'leer las pistas'
    ConvertFrom-AppGoogleTracks -Response $response
}

function Read-AppGoogleTracks {
    <#
    .SYNOPSIS
        Pistas de la app, leídas en una edición que se descarta. No cambia nada.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Session)

    $editId = New-AppGoogleEdit -Session $Session
    try { Get-AppGoogleTracks -Session $Session -EditId $editId }
    finally { Remove-AppGoogleEdit -Session $Session -EditId $editId }
}

function Read-AppGoogleState {
    <#
    .SYNOPSIS
        Pistas y paquetes de la app para el plan, leídos en una edición que se descarta.
    .DESCRIPTION
        Los paquetes solo informan: si no se pueden leer, el plan sigue y dice por qué.
    .OUTPUTS
        @{ Tracks; Bundles = @{ Code; Sha256 }[]; BundlesError = '' o el motivo }
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Session)

    $editId = New-AppGoogleEdit -Session $Session
    try {
        $state = @{ Tracks = @(Get-AppGoogleTracks -Session $Session -EditId $editId); Bundles = @(); BundlesError = '' }
        try {
            $response = Invoke-AppGoogleApi -Session $Session -Method 'GET' -Path "edits/$editId/bundles" -Action 'leer los paquetes'
            $state.Bundles = @($response.bundles | Where-Object { $_ } | ForEach-Object { @{ Code = [long]$_.versionCode; Sha256 = [string]$_.sha256 } })
        }
        catch { $state.BundlesError = $_.Exception.Message }
        return $state
    }
    finally { Remove-AppGoogleEdit -Session $Session -EditId $editId }
}

function Set-AppGoogleTrackRelease {
    <#
    .SYNOPSIS
        Asigna el código de versión a la pista, con su nombre, estado y notas, dentro de la edición.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Session,
        [Parameter(Mandatory)][string]$EditId,
        [Parameter(Mandatory)][string]$Track,
        [Parameter(Mandatory)][long]$VersionCode,
        [Parameter(Mandatory)][string]$Status,
        [Parameter(Mandatory)][string]$Name,
        [AllowEmptyCollection()][object[]]$Notes = @()
    )

    # Los códigos de versión son int64, que en el JSON de Google van como texto.
    $release = @{ name = $Name; versionCodes = @("$VersionCode"); status = $Status }
    if ($Notes.Count -gt 0) {
        $release.releaseNotes = @($Notes | ForEach-Object { @{ language = $_.Language; text = $_.Text } })
    }
    $null = Invoke-AppGoogleApi -Session $Session -Method 'PUT' -Path "edits/$EditId/tracks/$([uri]::EscapeDataString($Track))" `
        -Body @{ track = $Track; releases = @($release) } -Action "asignar la pista '$Track'"
}

function Submit-AppGoogleEdit {
    <#
    .SYNOPSIS
        Confirma la edición. Devuelve '' si Google la aceptó, o el motivo si no se sabe.
    .DESCRIPTION
        Con ERROR_IF_IN_REVIEW, un cambio que ya esté en revisión hace fallar la confirmación. El
        valor por omisión de la API cancelaría esa revisión sin preguntar.

        Sin respuesta o con un 5xx no se sabe si el cambio se aplicó: no se lanza, para que quien
        llama lo compruebe leyendo la pista.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable]$Session, [Parameter(Mandatory)][string]$EditId)

    $r = Invoke-AppGoogleHttp -Method 'POST' -TimeoutSec 300 -Headers @{ Authorization = "Bearer $($Session.Token)" } `
        -Uri "$($script:AppGoogleApi)/androidpublisher/v3/applications/$($Session.Package)/edits/${EditId}:commit?changesInReviewBehavior=ERROR_IF_IN_REVIEW"
    if ($r.StatusCode -ge 200 -and $r.StatusCode -lt 300) { return '' }
    $message = Get-AppGoogleErrorMessage -StatusCode $r.StatusCode -Content $r.Content -Action 'confirmar la edición' -Package $Session.Package
    if ($r.StatusCode -eq 0 -or $r.StatusCode -ge 500) { return $message }
    throw $message
}

function Test-AppGoogleRelease {
    <#
    .SYNOPSIS
        Lee la pista de nuevo y comprueba que tiene el código de versión con el estado pedido.
    .OUTPUTS
        '' si lo tiene, o qué se encontró en su lugar.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][hashtable]$Session,
        [Parameter(Mandatory)][string]$Track,
        [Parameter(Mandatory)][long]$VersionCode,
        [Parameter(Mandatory)][string]$Status,
        [int]$Attempts = 4,
        [int]$DelaySeconds = 10
    )

    $why = ''
    foreach ($attempt in 1..$Attempts) {
        try {
            $target = Read-AppGoogleTracks -Session $Session | Where-Object { $_.Name -ceq $Track } | Select-Object -First 1
            $release = $target.Releases | Where-Object { $_.Codes -contains $VersionCode } | Select-Object -First 1
            if ($release -and $release.Status -ceq $Status) { return '' }
            $why = if ($release) { "la pista '$Track' tiene el código $VersionCode en estado '$($release.Status)', se esperaba '$Status'" }
                   else { "la pista '$Track' todavía no muestra el código $VersionCode" }
        }
        catch { $why = "no se pudo leer la pista '$Track' para buscar el código ${VersionCode}: $($_.Exception.Message)" }
        if ($attempt -lt $Attempts) { Start-Sleep -Seconds $DelaySeconds }
    }
    return $why
}

function Format-AppGoogleReleases {
    <#
    .SYNOPSIS
        Versiones de una pista en una línea: `37 (1.4.2) completed, 1.5.0 (38) inProgress 10 %`.
    .DESCRIPTION
        Los códigos van entre paréntesis solo si el nombre no los contiene todos. Un número que es
        parte de otro, como el 39 de 1.39.0, no cuenta.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyCollection()][object[]]$Releases = @())

    if ($Releases.Count -eq 0) { return '(vacía)' }
    return (@($Releases | ForEach-Object {
                $name = $_.Name
                $missing = @($_.Codes | Where-Object { $name -notmatch "(?<![\w.])$_(?![\w.])" })
                $codes = if ($missing.Count -gt 0) { "($($_.Codes -join ', '))" }
                $text = @($name, $codes, $_.Status | Where-Object { $_ }) -join ' '
                if ($_.Fraction) { $text += " $([Math]::Round(100 * [double]$_.Fraction, 2)) %" }
                $text
            }) -join ', ')
}

# ── Subida ───────────────────────────────────────────────────────────────────

function Send-AppGoogleBundle {
    <#
    .SYNOPSIS
        Sube el .aab a la edición con el protocolo reanudable y devuelve el recurso Bundle.
    .DESCRIPTION
        El archivo va por partes. Cada parte tiene su propio tiempo límite, así que una conexión
        lenta no agota el de toda la subida y un corte cuesta como mucho una parte. Tras un
        corte o un 5xx se espera, se pregunta al servidor cuánto guardó y se sigue desde ahí.
        Un 4xx es definitivo y no se reintenta.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Session,
        [Parameter(Mandatory)][string]$EditId,
        [Parameter(Mandatory)][hashtable]$Bundle,
        # Múltiplo de 256 KiB, como exige el protocolo.
        [int]$ChunkSize = 8MB,
        [int]$ChunkTimeoutSec = 300,
        [int]$MaxFailures = 5
    )

    $action = 'subir el paquete'
    $auth = "Bearer $($Session.Token)"
    $total = [long]$Bundle.Size
    $start = Invoke-AppGoogleHttp -Method 'POST' -Headers @{
        Authorization             = $auth
        'X-Upload-Content-Type'   = 'application/octet-stream'
        'X-Upload-Content-Length' = "$total"
    } -Uri "$($script:AppGoogleApi)/upload/androidpublisher/v3/applications/$($Session.Package)/edits/$EditId/bundles?uploadType=resumable"
    if ($start.StatusCode -lt 200 -or $start.StatusCode -ge 300) {
        throw (Get-AppGoogleErrorMessage -StatusCode $start.StatusCode -Content $start.Content -Action $action -Package $Session.Package)
    }
    $uploadUri = $start.Headers['Location']
    if (-not $uploadUri) { throw 'La API de Google Play no devolvió la sesión de subida (cabecera Location). No se subió nada.' }

    $offset = [long]0
    $failures = 0
    $askStatus = $false
    $shown = 0
    $stream = [IO.File]::OpenRead($Bundle.Path)
    try {
        while ($true) {
            $chunk = $null
            $range = "bytes */$total"
            if (-not $askStatus) {
                $chunk = New-Object byte[] ([Math]::Min([long]$ChunkSize, $total - $offset))
                [void]$stream.Seek($offset, [IO.SeekOrigin]::Begin)
                $filled = 0
                while ($filled -lt $chunk.Length) {
                    $n = $stream.Read($chunk, $filled, $chunk.Length - $filled)
                    if ($n -le 0) { throw "'$($Bundle.Path)' cambió durante la subida." }
                    $filled += $n
                }
                $range = "bytes $offset-$($offset + $chunk.Length - 1)/$total"
            }
            $r = Invoke-AppGoogleHttp -Method 'PUT' -Uri $uploadUri -Body $chunk -ContentType 'application/octet-stream' `
                -Headers @{ Authorization = $auth; 'Content-Range' = $range } -TimeoutSec $ChunkTimeoutSec

            if ($r.StatusCode -in 200, 201) { return ($r.Content | ConvertFrom-Json) }
            if ($r.StatusCode -eq 308) {
                # Manda lo que el servidor dice que guardó, no lo que se envió.
                $stored = [long]0
                if ("$($r.Headers['Range'])" -match '(\d+)-(\d+)\s*$') { $stored = [long]$Matches[2] + 1 }
                if ($stored -gt $offset) { $failures = 0 }
                elseif (-not $askStatus) { $failures++ }
                $offset = $stored
                $askStatus = $false
                # Todo guardado y sin respuesta final: se vuelve a preguntar, no queda qué enviar.
                if ($offset -ge $total) { $failures++; $askStatus = $true }
                $percent = [int][Math]::Floor(100 * $offset / $total)
                if ($percent -ge $shown + 20) { $shown = $percent; Write-Host "  $percent %" -ForegroundColor DarkGray }
            }
            elseif ($r.StatusCode -eq 0 -or $r.StatusCode -ge 500) {
                $failures++
                $askStatus = $true
            }
            else {
                throw (Get-AppGoogleErrorMessage -StatusCode $r.StatusCode -Content $r.Content -Action $action -Package $Session.Package)
            }
            if ($failures -gt $MaxFailures) {
                throw ("La subida se cortó $failures veces seguidas y no avanza. Repita -Apply.`n" +
                    (Get-AppGoogleErrorMessage -StatusCode $r.StatusCode -Content $r.Content -Action $action -Package $Session.Package))
            }
            if ($askStatus) {
                Start-Sleep -Milliseconds ([int](1000 * [Math]::Pow(2, $failures - 1)) + (Get-Random -Minimum 0 -Maximum 1000))
            }
        }
    }
    finally { $stream.Dispose() }
}
