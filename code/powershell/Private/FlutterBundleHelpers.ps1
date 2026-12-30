# FlutterBundleHelpers.ps1
# El Android App Bundle de `Invoke-FlutterBuild -AppBundle` (ADR 0032).
#
#   Find-FlutterBundleOutput     - los .aab que dejó Gradle para un flavor.
#   Resolve-FlutterBundleOutput  - lo mismo, pero falla si no hay exactamente uno.
#   Resolve-Keytool              - ruta de keytool, del JDK de JAVA_HOME o del PATH.
#   Get-JarSignerSubject         - sujetos de los certificados con que está firmado un archivo.
#   Assert-FlutterBundleSigning  - falla si el bundle no tiene firma o tiene la de debug.
#
# La firma se comprueba en el archivo generado y no en la configuración ni en la salida del build:
# un proyecto Flutter recién creado firma el release con la clave de debug y compila sin error.

function Find-FlutterBundleOutput {
    <#
    .SYNOPSIS
        Los .aab de release que hay en OutputDir para un flavor (o para ninguno).
    .DESCRIPTION
        Gradle deja el bundle en release/app-release.aab, o en
        <flavor>Release/app-<flavor>-release.aab. Se reconoce por la carpeta, sin distinguir
        mayúsculas, como hace Flutter (findBundleFile en flutter_tools): Gradle conserva las del
        proyecto y en Linux `uatPeruRelease` no es `uatperuRelease`.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OutputDir,
        [string]$Flavor
    )

    $folder = "${Flavor}release"
    Get-ChildItem -LiteralPath $OutputDir -Filter '*release.aab' -File -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.Directory.Name -eq $folder }
}

function Resolve-FlutterBundleOutput {
    <#
    .SYNOPSIS
        Ruta absoluta del bundle que produjo `flutter build appbundle` en OutputDir.
    .DESCRIPTION
        Falla nombrando lo que hay en la carpeta si no lo encuentra, como Resolve-FlutterApkOutput.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OutputDir,
        [string]$Flavor
    )

    $found = @(Find-FlutterBundleOutput -OutputDir $OutputDir -Flavor $Flavor)
    if ($found.Count -eq 1) { return $found[0].FullName }

    $expected = if ($Flavor) { "${Flavor}Release/app-$Flavor-release.aab" } else { 'release/app-release.aab' }
    $all = @(Get-ChildItem -LiteralPath $OutputDir -Filter '*.aab' -File -Recurse -ErrorAction SilentlyContinue |
             ForEach-Object { "$($_.Directory.Name)/$($_.Name)" })
    $list = if ($all.Count) { $all -join ', ' } else { '(ninguno)' }
    # Sin flavor pero Gradle dejó uno con flavor: al env file le falta MACSS_FLUTTER_FLAVOR.
    $hint = if (-not $Flavor -and ($all | Where-Object { $_ -match '^.+Release/' -and $_ -notmatch '^release/' })) {
        ' El proyecto tiene flavors: declare MACSS_FLUTTER_FLAVOR en el env file.'
    } else { '' }
    throw "No se encontró el bundle esperado '$expected' en '$OutputDir'. Bundles en la carpeta: $list.$hint"
}

function Resolve-Keytool {
    <#
    .SYNOPSIS
        Ruta de keytool: la del JDK de JAVA_HOME o, si no está ahí, la del PATH.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($env:JAVA_HOME) {
        foreach ($name in 'keytool.exe', 'keytool') {
            $candidate = Join-Path (Join-Path $env:JAVA_HOME 'bin') $name
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
        }
    }
    $command = Get-Command -Name 'keytool' -CommandType Application -ErrorAction SilentlyContinue |
               Select-Object -First 1
    if ($command) { return $command.Source }

    throw ("No se encontró keytool, que hace falta para comprobar con qué certificado queda firmado " +
           "el bundle. Viene con el JDK: declare JAVA_HOME con la carpeta del JDK (por ejemplo, la " +
           "carpeta jbr de Android Studio) o agregue su carpeta bin al PATH.")
}

function Get-JarSignerSubject {
    <#
    .SYNOPSIS
        Sujetos de los certificados con que está firmado un .aab. Nada si no tiene firma.
    .DESCRIPTION
        Lee los certificados en PEM (-rfc) y no el texto "Owner: ...": ese texto sale traducido al
        idioma del equipo. Un archivo sin firma no es un error para keytool, que termina con 0.
    .OUTPUTS
        string por certificado. Envolver en @() al contar.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Keytool
    )

    $output = @(& $Keytool -printcert -rfc -jarfile $Path) -join "`n"
    if ($LASTEXITCODE -ne 0) {
        throw "keytool no pudo leer la firma de '$Path' (código $LASTEXITCODE): $output"
    }
    $pattern = '-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----'
    foreach ($match in [regex]::Matches($output, $pattern)) {
        $bytes = [Convert]::FromBase64String($match.Groups[1].Value)
        $cert = New-Object -TypeName System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, $bytes)
        $cert.Subject
    }
}

function Assert-FlutterBundleSigning {
    <#
    .SYNOPSIS
        Falla si el bundle no tiene firma o si la tiene con el certificado de debug de Android.
    .DESCRIPTION
        -AllowDebugSigning solo admite la firma de debug, con un aviso. Un archivo sin firma falla
        siempre.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Keytool,
        [switch]$AllowDebugSigning
    )

    $howTo = "Declare la clave de subida en android/key.properties (storeFile, storePassword, keyAlias, " +
             "keyPassword) y compruebe que android/app/build.gradle(.kts) la use en el signingConfig de release."

    $subjects = @(Get-JarSignerSubject -Path $Path -Keytool $Keytool)
    if ($subjects.Count -eq 0) {
        throw "El bundle '$Path' no tiene firma y Google Play lo rechazaría. $howTo"
    }

    if ($subjects | Where-Object { $_ -match '(^|,\s*)CN=Android Debug\s*(,|$)' }) {
        if (-not $AllowDebugSigning) {
            throw ("El bundle '$Path' quedó firmado con el certificado de debug de Android y Google Play " +
                   "lo rechazaría. $howTo Para compilar con la firma de debug a propósito, use -AllowDebugSigning.")
        }
        Write-Warning "El bundle está firmado con el certificado de debug de Android: Google Play lo rechazará."
        return
    }
    Write-Host "Firmado por: $($subjects -join ' | ')" -ForegroundColor Cyan
}
