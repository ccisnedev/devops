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
