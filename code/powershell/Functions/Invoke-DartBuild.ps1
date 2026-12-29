<#
.SYNOPSIS
Compila un CLI Dart a un ejecutable nativo de un solo archivo, uno por ambiente.

.DESCRIPTION
`Invoke-DartBuild` ejecuta `dart pub get` y `dart compile exe` en el proyecto actual (donde esta
`pubspec.yaml`) y deja el binario en `release/` (o -OutputDir). Con -EnvFile, cada clave del
archivo salvo las MACSS_* llega al binario como `-DCLAVE=valor` (`String.fromEnvironment`), con la
misma regla que `Invoke-FlutterBuild` (ADR 0018).

Usa `dart compile exe` y no `dart build cli` (ADR 0029): en Dart 3.11 `dart build cli` esta en
preview, no acepta -D, no deja elegir el nombre del ejecutable ni compilar para otro sistema, y
su salida es una carpeta bundle/ que hay que distribuir entera. Su unica ventaja son los build
hooks; si el proyecto o una dependencia los tiene, `dart compile exe` falla y el cmdlet muestra
el error.

El nombre del binario sale, en este orden, de -Name, de la clave del env file que termina en
`BINARY_NAME` (`MA_BINARY_NAME`, `SKILLWIRE_BINARY_NAME`) o del `name` de pubspec.yaml. La
extension .exe se agrega solo si el destino es Windows. Asi `.env.uat` con `MA_BINARY_NAME=ma-uat`
produce `release/ma-uat.exe`, y uat, produccion y dev conviven en la misma carpeta.

Falla antes de compilar si el env file no existe, si no cumple el `.env.example` del proyecto
(claves que faltan o vacias), si un valor tiene una coma (`dart compile exe` parte -D en las
comas y el valor llegaria truncado) o si el nombre no es valido. Despues de compilar verifica que
el archivo exista y sea un ejecutable del sistema pedido (PE en Windows, ELF en Linux).

Lo que entra en el binario se puede leer descompilandolo: las claves con nombre de secreto (KEY,
SECRET, PASSWORD) producen un aviso.

.PARAMETER EnvFile
Env file del ambiente (.env.dev, .env.uat, .env.production). Sus claves, salvo las MACSS_*,
llegan al binario como defines.

.PARAMETER Name
Nombre del binario sin extension. Sin -Name se usa la clave *_BINARY_NAME del env file o el name
del pubspec. Si el env file declara la clave, -Name tiene que coincidir.

.PARAMETER Target
Entrypoint, relativo al proyecto. Por omision bin/<paquete>.dart o el unico .dart de bin/.

.PARAMETER OutputDir
Carpeta del binario, relativa al proyecto o absoluta. Por omision `release`.

.PARAMETER TargetOs
Sistema de destino (`--target-os`). Por omision el del equipo. Dart solo compila de forma cruzada
hacia Linux (desde Dart 3.8).

.PARAMETER TargetArch
Arquitectura de destino (`--target-arch`). Requiere -TargetOs.

.OUTPUTS
[pscustomobject] con Path, Name, TargetOs, TargetArch, Defines (solo los nombres) y SizeBytes.

.EXAMPLE
Invoke-DartBuild -EnvFile .env.uat
Compila release/ma-uat.exe con MA_FLAVOR, MA_API_BASE y MA_BINARY_NAME de .env.uat.

.EXAMPLE
Invoke-DartBuild -EnvFile .env.production -TargetOs linux -TargetArch x64
Compila release/ma, un ELF para Linux x64, desde Windows.

.EXAMPLE
Invoke-DartBuild
Sin env file: release/<name del pubspec>.exe, sin defines.

.NOTES
Versión: 1.0.0
Autor: @ccisnedev
#>
function Invoke-DartBuild {
    [CmdletBinding()]
    param(
        [string]$EnvFile,
        [string]$Name,
        [string]$Target,
        [string]$OutputDir = 'release',
        [ValidateSet('linux', 'windows', 'macos')][string]$TargetOs,
        [ValidateSet('arm', 'arm64', 'ia32', 'riscv32', 'riscv64', 'x64')][string]$TargetArch
    )

    if ($TargetArch -and -not $TargetOs) {
        throw "-TargetArch requiere -TargetOs (dart compile exe no acepta una arquitectura sin sistema)."
    }

    $projectRoot = (Get-Location).ProviderPath
    $pubspec = Read-DartPubspec -Path (Join-Path $projectRoot 'pubspec.yaml')
    Write-Host "Paquete: $($pubspec.Name) $($pubspec.Version)" -ForegroundColor Cyan

    # Env file (misma regla que Invoke-FlutterBuild, ADR 0018): se lee antes de compilar nada.
    $buildEnv = $null
    if ($EnvFile) {
        $buildEnv = Get-FlutterBuildEnv -Path $EnvFile
        Write-Host "Env file: $($buildEnv.Path)" -ForegroundColor Cyan
        $keys = if ($buildEnv.Defines.Count) { $buildEnv.Defines.Keys -join ', ' } else { '(ninguno)' }
        Write-Host "Defines: $keys" -ForegroundColor Cyan
        foreach ($key in $buildEnv.SecretLikeKeys) {
            Write-Warning "La clave '$key' parece un secreto y quedará dentro del binario, que se puede descompilar."
        }
    }

    $contractProblems = @(Test-FlutterEnvContract -ProjectRoot $projectRoot -BuildEnv $buildEnv)
    if ($contractProblems.Count) {
        throw ("El env file no cumple el .env.example del proyecto:`n  - " + ($contractProblems -join "`n  - "))
    }

    $defines = if ($buildEnv) { $buildEnv.Defines } else { [ordered]@{} }
    $defineArgs = @(ConvertTo-DartDefineArguments -Defines $defines)

    $binaryName = Resolve-DartBinaryName -BuildEnv $buildEnv -Name $Name -PackageName $pubspec.Name
    $entrypoint = Resolve-DartEntrypoint -ProjectRoot $projectRoot -PackageName $pubspec.Name -Target $Target

    $os = if ($TargetOs) { $TargetOs } else { Get-DartHostOs }
    $targetArgs = @()
    if ($TargetOs) { $targetArgs += "--target-os=$TargetOs" }
    if ($TargetArch) { $targetArgs += "--target-arch=$TargetArch" }

    $outDir = if ([System.IO.Path]::IsPathRooted($OutputDir)) { $OutputDir } else { Join-Path $projectRoot $OutputDir }
    if (-not (Test-Path -LiteralPath $outDir)) {
        New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    }
    $outPath = Join-Path $outDir (Get-DartBinaryFileName -Name $binaryName -TargetOs $os)
    # Un binario viejo con el mismo nombre haria pasar por bueno un build que no escribio nada.
    if (Test-Path -LiteralPath $outPath) { Remove-Item -LiteralPath $outPath -Force }

    $archText = if ($TargetArch) { "/$TargetArch" } else { '' }
    Write-Host "Entrypoint: $entrypoint -> $outPath ($os$archText)" -ForegroundColor Cyan

    Write-Host "dart pub get..." -ForegroundColor Yellow
    $pubOut = & dart pub get 2>&1
    if ($LASTEXITCODE -ne 0) {
        $pubOut | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
        throw "dart pub get falló (código $LASTEXITCODE)."
    }

    Write-Host "dart compile exe..." -ForegroundColor Yellow
    $compileOut = & dart compile exe $entrypoint -o $outPath @targetArgs @defineArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        $compileOut | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
        throw "dart compile exe falló (código $LASTEXITCODE)."
    }

    if (-not (Test-Path -LiteralPath $outPath -PathType Leaf)) {
        throw "dart compile exe terminó sin error pero no existe '$outPath'."
    }
    if (-not (Test-DartBinaryFormat -Path $outPath -TargetOs $os)) {
        throw "'$outPath' no es un binario de $os. Verifique 'dart --version' (la compilación cruzada requiere Dart >= 3.8)."
    }

    $size = (Get-Item -LiteralPath $outPath).Length
    Write-Host ("Binario generado: {0} ({1:N1} MB)" -f $outPath, ($size / 1MB)) -ForegroundColor Green

    return [pscustomobject]@{
        Path       = $outPath
        Name       = $binaryName
        TargetOs   = $os
        TargetArch = if ($TargetArch) { $TargetArch } else { $null }
        Defines    = [string[]]@($defines.Keys)
        SizeBytes  = $size
    }
}
