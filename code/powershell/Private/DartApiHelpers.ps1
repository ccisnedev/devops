# DartApiHelpers.ps1
# Helpers de Publish-DartApi (ADR 0022): identidad desde pubspec.yaml, configuracion de
# publish.yaml, compuerta de la version del SDK, compilacion cruzada a Linux, empaquetado y
# sondeo del plan. Los que no tocan el sistema son puros y se prueban sin proyecto ni servidor.

function Get-DartMinimumVersion {
    <#
    .SYNOPSIS
    Version minima del SDK de Dart para `dart compile exe --target-os`.

    .DESCRIPTION
    Antes de 3.8 solo se puede compilar para el sistema operativo del propio equipo, y un binario
    de Windows no corre en el servidor Linux.
    #>
    [CmdletBinding()]
    [OutputType([version])]
    param()
    return [version]'3.8.0'
}

function Read-DartPubspec {
    <#
    .SYNOPSIS
    Lee `name` y `version` de un pubspec.yaml.

    .DESCRIPTION
    Solo las claves de primer nivel (columna 0): un `name:` anidado, por ejemplo bajo
    `executables:`, no es la identidad del paquete. No usa un parser YAML completo porque el
    pubspec solo se consulta por estas dos claves y asi no depende del modulo powershell-yaml.

    `Version` es la declarada tal cual (`1.2.3+4`); `BaseVersion` es la misma sin la metadata de
    build (`1.2.3`), que es la que entra en el identificador de release y en APP_VERSION.

    .PARAMETER Path
    Ruta al pubspec.yaml.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "No se encontró pubspec.yaml en '$Path'."
    }

    $lines = @(Get-Content -LiteralPath $Path)

    $read = {
        param([string]$Key)
        foreach ($l in $lines) {
            if ($l -match ('^' + $Key + '\s*:\s*(.*?)\s*(#.*)?$')) {
                return $Matches[1].Trim().Trim("'", '"')
            }
        }
        return ''
    }

    $name = & $read 'name'
    $version = & $read 'version'

    if (-not $name) {
        throw "pubspec.yaml no declara 'name:'. La identidad del servicio se lee de ahí."
    }
    if (-not $version) {
        throw "pubspec.yaml no declara 'version:'. La versión del release se lee de ahí."
    }

    return [pscustomobject]@{
        Name        = $name
        Version     = $version
        BaseVersion = ($version -split '\+')[0]
    }
}

function Resolve-DartApiConfig {
    <#
    .SYNOPSIS
    Resuelve la configuracion de despliegue de una API Dart: pubspec.yaml + publish.yaml.

    .DESCRIPTION
    Reglas (ADR 0022):
      - name:      `name:` de publish.yaml (override) > `name` de pubspec.yaml. Existe el override
                   porque el nombre del paquete puede llevar mayusculas y el proceso de pm2 o la
                   unidad de systemd conviene en minusculas. Sin override se usa el del pubspec
                   tal cual y se marca NameHasUppercase para que el cmdlet lo avise.
      - version:   siempre de pubspec.yaml (sin build metadata).
      - runtime:   entrypoint (default bin/server.dart: el fuente que se compila),
                   processManager (default pm2), useSudo (default false), sharedPaths.
      - health:    retries (default 6), interval en segundos (default 3).
      - api:       basePath, donde se hace el health: {basePath}/health.

    .PARAMETER PublishConfig
    publish.yaml ya parseado (ConvertFrom-Yaml) o hashtable equivalente.

    .PARAMETER Pubspec
    Resultado de Read-DartPubspec.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        $PublishConfig,

        [Parameter(Mandatory = $true)]
        $Pubspec
    )

    $rt = if ($PublishConfig) { $PublishConfig.runtime } else { $null }

    # ─── Identidad ───
    $override = if ($PublishConfig -and $PublishConfig.name) { "$($PublishConfig.name)".Trim() } else { '' }
    $name = if ($override) { $override } else { $Pubspec.Name }

    # El nombre acaba en rutas remotas (/opt/app/<name>), en /tmp y en la linea de un unit file.
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]*$') {
        $origen = if ($override) { "'name:' de publish.yaml" } else { "'name' de pubspec.yaml" }
        throw "El nombre '$name' ($origen) no es válido para un servicio: use letras, dígitos, '_', '.' o '-', y empiece por letra o dígito."
    }

    # ─── Runtime ───
    $entrypoint = if ($rt -and $rt.entrypoint) { "$($rt.entrypoint)" } else { 'bin/server.dart' }
    $entrypoint = ($entrypoint -replace '\\', '/') -replace '^(\./)+', ''
    if ($entrypoint.StartsWith('/') -or $entrypoint -match '(^|/)\.\.(/|$)') {
        throw "runtime.entrypoint '$entrypoint' debe ser una ruta relativa dentro del proyecto."
    }

    $processManager = if ($rt -and $rt.processManager) { "$($rt.processManager)" } else { 'pm2' }
    if ($processManager -notin @('systemd', 'pm2')) {
        throw "Process manager '$processManager' no soportado. Use 'systemd' o 'pm2'."
    }

    $useSudo = if ($rt -and ($null -ne $rt.useSudo)) { [bool]$rt.useSudo } else { $false }

    # sharedPaths se normaliza igual que en Publish-NodeApi (ADR 0003, ADR 0014).
    $sharedPaths = @((Resolve-NodeRuntime -PublishConfig $PublishConfig).SharedPaths)

    # ─── Health ───
    $health = if ($PublishConfig) { $PublishConfig.health } else { $null }
    $toPositive = {
        param($value, [int]$default, [string]$what)
        if ($null -eq $value -or "$value" -eq '') { return $default }
        $n = 0
        if (-not [int]::TryParse("$value", [ref]$n) -or $n -lt 1) {
            throw "health.$what debe ser un entero positivo (recibido '$value')."
        }
        return $n
    }
    $retries  = & $toPositive $(if ($health) { $health.retries } else { $null }) 6 'retries'
    $interval = & $toPositive $(if ($health) { $health.interval } else { $null }) 3 'interval'

    return [pscustomobject]@{
        Name             = $name
        NameFromOverride = [bool]$override
        NameHasUppercase = ($name -cmatch '[A-Z]')
        Version          = $Pubspec.BaseVersion
        Entrypoint       = $entrypoint
        ProcessManager   = $processManager
        UseSudo          = $useSudo
        SharedPaths      = $sharedPaths
        HealthRetries    = $retries
        HealthInterval   = $interval
        BasePath         = (Resolve-ApiBasePath -PublishConfig $PublishConfig)
        RuntimeEnv       = if ($rt) { $rt.env } else { $null }
        Processes        = if ($rt) { $rt.processes } else { $null }
        Restart          = if ($rt -and $rt.restart) { "$($rt.restart)" } else { 'always' }
        RestartDelaySec  = if ($rt -and $rt.restartDelaySec) { [int]$rt.restartDelaySec } else { 5 }
    }
}

function Test-DartSdkVersion {
    <#
    .SYNOPSIS
    Decide si la salida de `dart --version` corresponde a un SDK que compila de forma cruzada.

    .DESCRIPTION
    `dart compile exe --target-os` aparece en Dart 3.8. Con un SDK anterior el binario saldria
    para el sistema del equipo (un .exe en Windows) y el despliegue fallaria en el servidor sin
    decir por que: por eso se comprueba antes de compilar y se falla diciendolo.

    Acepta la salida tal cual: `Dart SDK version: 3.9.2 (stable) (...) on "windows_x64"`. Un
    texto que no se puede interpretar es un rechazo, no un permiso: sin version no hay garantia.

    .PARAMETER VersionOutput
    Salida de `dart --version` (stdout y stderr).

    .PARAMETER MinimumVersion
    Version minima. Por defecto 3.8.0.

    .OUTPUTS
    PSCustomObject con Ok, Version ([version] o $null) y Text (para mostrar).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$VersionOutput,
        [Parameter()][version]$MinimumVersion = (Get-DartMinimumVersion)
    )

    if ($VersionOutput -notmatch 'Dart SDK version:\s*(\d+)\.(\d+)\.(\d+)') {
        return [pscustomobject]@{
            Ok      = $false
            Version = $null
            Text    = "no se pudo leer la versión del SDK de Dart de la salida de 'dart --version'"
        }
    }

    $found = [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])"
    if ($found -lt $MinimumVersion) {
        return [pscustomobject]@{
            Ok      = $false
            Version = $found
            Text    = "Dart $found no puede compilar para Linux desde este equipo: la compilación cruzada " +
                      "(--target-os) requiere Dart >= $MinimumVersion. Actualice el SDK."
        }
    }

    return [pscustomobject]@{
        Ok      = $true
        Version = $found
        Text    = "Dart $found (compilación cruzada a Linux disponible, mínimo $MinimumVersion)"
    }
}

function Get-DartSdkStatus {
    <#
    .SYNOPSIS
    Ejecuta `dart --version` y devuelve el resultado de Test-DartSdkVersion.
    #>
    [CmdletBinding()]
    param()

    if (-not (Get-Command dart -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{
            Ok      = $false
            Version = $null
            Text    = "'dart' no está en el PATH. Instale el SDK de Dart (>= $(Get-DartMinimumVersion))."
        }
    }

    # Desde Dart 2.x la version sale por stdout; en SDK viejos salia por stderr. Se leen los dos.
    $salida = (& dart --version 2>&1 | ForEach-Object { "$_" }) -join "`n"
    return Test-DartSdkVersion -VersionOutput $salida
}

function Get-DartCompileArguments {
    <#
    .SYNOPSIS
    Argumentos de `dart compile exe` para un binario Linux x64.

    .PARAMETER Entrypoint
    Fuente Dart a compilar, relativo al proyecto.

    .PARAMETER OutputPath
    Ruta del binario. El directorio padre tiene que existir: dart no lo crea.

    .PARAMETER AppVersion
    Version que queda compilada en el binario como la constante de entorno APP_VERSION.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory = $true)][string]$Entrypoint,
        [Parameter(Mandatory = $true)][string]$OutputPath,
        [Parameter(Mandatory = $true)][string]$AppVersion
    )

    return @(
        'compile', 'exe', $Entrypoint,
        '-o', $OutputPath,
        '--target-os=linux', '--target-arch=x64',
        "-DAPP_VERSION=$AppVersion"
    )
}

function Test-ElfBinary {
    <#
    .SYNOPSIS
    Indica si un archivo es un binario ELF (primeros 4 bytes: 0x7F 'E' 'L' 'F').

    .DESCRIPTION
    Comprueba que la compilacion cruzada produjo realmente un binario de Linux y no, por ejemplo,
    un ejecutable de Windows (MZ) de un SDK que ignoro --target-os.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }

    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $head = New-Object byte[] 4
        $read = $stream.Read($head, 0, 4)
    } finally {
        $stream.Dispose()
    }

    return ($read -eq 4 -and $head[0] -eq 0x7F -and $head[1] -eq 0x45 -and $head[2] -eq 0x4C -and $head[3] -eq 0x46)
}

function Invoke-DartBuild {
    <#
    .SYNOPSIS
    Compila el proyecto Dart a un binario Linux x64: `dart pub get` + `dart compile exe`.

    .DESCRIPTION
    Compila en el sitio, dentro del proyecto: las dependencias por ruta (`path: ../shared_pkg`) se
    resuelven relativas al pubspec, y copiar el proyecto a otro directorio las rompe. El binario
    se escribe fuera del arbol (-OutputPath) para no ensuciarlo. Verifica que exista y que sea ELF.

    .PARAMETER ProjectRoot
    Directorio del proyecto (donde esta pubspec.yaml).

    .PARAMETER Entrypoint
    Fuente Dart a compilar.

    .PARAMETER OutputPath
    Donde queda el binario.

    .PARAMETER AppVersion
    Version a compilar como APP_VERSION.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$Entrypoint,
        [Parameter(Mandatory = $true)][string]$OutputPath,
        [Parameter(Mandatory = $true)][string]$AppVersion
    )

    if (-not (Test-Path -LiteralPath (Join-Path $ProjectRoot ($Entrypoint -replace '/', [IO.Path]::DirectorySeparatorChar)))) {
        throw "El entrypoint '$Entrypoint' no existe en $ProjectRoot. Verifique runtime.entrypoint en publish.yaml."
    }

    $outDir = Split-Path -Parent $OutputPath
    if ($outDir -and -not (Test-Path -LiteralPath $outDir)) {
        New-Item -ItemType Directory -Path $outDir -Force | Out-Null
    }
    Remove-Item -LiteralPath $OutputPath -Force -ErrorAction SilentlyContinue

    Push-Location -LiteralPath $ProjectRoot
    try {
        Write-Host "    dart pub get..." -ForegroundColor DarkGray
        $pubOut = & dart pub get 2>&1
        if ($LASTEXITCODE -ne 0) {
            $pubOut | ForEach-Object { Write-Host "    $_" -ForegroundColor Red }
            throw "dart pub get falló con código $LASTEXITCODE"
        }

        Write-Host "    dart compile exe ($Entrypoint -> linux/x64)..." -ForegroundColor DarkGray
        $dartArgs = Get-DartCompileArguments -Entrypoint $Entrypoint -OutputPath $OutputPath -AppVersion $AppVersion
        $compileOut = & dart @dartArgs 2>&1
        if ($LASTEXITCODE -ne 0) {
            $compileOut | ForEach-Object { Write-Host "    $_" -ForegroundColor Red }
            throw "dart compile exe falló con código $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }

    if (-not (Test-Path -LiteralPath $OutputPath)) {
        throw "dart compile exe terminó sin error pero no existe el binario '$OutputPath'."
    }
    if (-not (Test-ElfBinary -Path $OutputPath)) {
        throw "El binario '$OutputPath' no es un ELF de Linux (¿el SDK ignoró --target-os?). Verifique 'dart --version' (>= 3.8)."
    }
}

function Resolve-DartReleaseIdentity {
    <#
    .SYNOPSIS
    Identificador de release de una API Dart: v{version}+{shortSha}, con la regla del arbol sucio.

    .DESCRIPTION
    Mismo helper (Get-ReleaseId) y mismo criterio que Publish-NodeApi cuando despliega algo cuya
    procedencia importa (build:false, ADR 0003): el binario sale de lo que hay en disco, asi que
    un arbol con cambios sin commitear daria un release cuyo sha no describe lo desplegado.

      - Arbol limpio:       v1.2.3+abc1234
      - Arbol sucio:        falla, salvo -AllowDirty: v1.2.3+abc1234-dirty
      - Sin repositorio git: v1.2.3 (igual que Node con build:true)

    -Lenient (para -Plan) no falla: marca el release como -dirty y sigue, porque un plan existe
    para mostrar lo que pasaria, no para negarse (ADR 0009).

    .PARAMETER ProjectRoot
    Directorio del proyecto; en un monorepo el guard se acota a este subarbol.

    .PARAMETER Version
    Version del pubspec (se descarta la build metadata).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter()][switch]$AllowDirty,
        [Parameter()][switch]$Lenient
    )

    $baseVersion = ($Version -split '\+')[0]

    $sha = "$(& git -C $ProjectRoot rev-parse --short HEAD 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0 -or -not $sha) {
        return [pscustomobject]@{
            ReleaseId = "v$baseVersion"
            GitSha    = ''
            InGitRepo = $false
            Dirty     = $false
        }
    }

    $dirty = -not (Test-CleanWorktree -Path $ProjectRoot)
    if ($dirty) {
        if (-not $AllowDirty -and -not $Lenient) {
            throw "El árbol de trabajo tiene cambios sin commitear. El binario se compila de lo que hay en disco y el release se identifica por el commit; commitee los cambios o use -AllowDirty."
        }
        if ($AllowDirty -and -not $Lenient) {
            Write-Warning "Árbol sucio: -AllowDirty compila el working dir. La release se marcará -dirty."
        }
        $sha = "$sha-dirty"
    }

    return [pscustomobject]@{
        ReleaseId = (Get-ReleaseId -Version $baseVersion -ShortSha $sha)
        GitSha    = $sha
        InGitRepo = $true
        Dirty     = $dirty
    }
}

function New-DartApiPackage {
    <#
    .SYNOPSIS
    Empaqueta el binario (bin/server) y, si se da, el env como .env en un tar.gz.

    .DESCRIPTION
    El env viaja DENTRO del tarball, sin las claves MACSS_DEPLOY_* (metadato de despliegue, ADR
    0004), en LF y UTF-8 sin BOM. Con -EnvLines vacio (el .env es un sharedPath, ADR 0014) no se
    incluye: el release lo enlaza desde shared/.

    Se arma en un directorio temporal para que el tar tenga exactamente esas entradas y nada del
    proyecto.

    .PARAMETER BinaryPath
    Binario compilado.

    .PARAMETER OutTarball
    Ruta del tar.gz de salida.

    .PARAMETER EnvLines
    Lineas del env file. $null = no incluir .env.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$BinaryPath,
        [Parameter(Mandatory = $true)][string]$OutTarball,
        [Parameter()][AllowNull()][AllowEmptyCollection()][string[]]$EnvLines = $null
    )

    $stage = Join-Path ([System.IO.Path]::GetTempPath()) "psdevops_dart_$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path (Join-Path $stage 'bin') -Force | Out-Null
    try {
        Copy-Item -LiteralPath $BinaryPath -Destination (Join-Path $stage 'bin/server') -Force

        $items = @('bin')
        if ($null -ne $EnvLines) {
            $clean = (Remove-DeployOnlyEnvKeys -Lines @($EnvLines)) -join "`n"
            [System.IO.File]::WriteAllText((Join-Path $stage '.env'), $clean + "`n", (New-Object System.Text.UTF8Encoding $false))
            $items += '.env'
        }

        Remove-Item -LiteralPath $OutTarball -Force -ErrorAction SilentlyContinue
        $tarOut = & tar -czf $OutTarball -C $stage @items 2>&1
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $OutTarball)) {
            throw "Error al crear el tarball: $($tarOut -join ' ')"
        }
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function New-DartApiPlanProbeScript {
    <#
    .SYNOPSIS
    Genera el bash de solo lectura con el que -Plan consulta el servidor.

    .DESCRIPTION
    Devuelve las lineas CURRENT:, RELEASE:, SERVICE: y, por sharedPath, SHARED:<path>:<estado>,
    mas las claves del shared/.env si $EnvKeysBlock lo trae. Es el mismo sondeo que usa
    Publish-NodeApi -Plan: el estado del servicio sale de New-NodeServiceProbeScript, que
    resuelve pm2 igual que el despliegue (issue #78) y distingue "no se pudo comprobar" de "no hay
    servicio".
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$RemoteRoot,
        [Parameter(Mandatory = $true)][string]$AppName,
        [Parameter(Mandatory = $true)][string]$Release,
        [Parameter(Mandatory = $true)][ValidateSet('pm2', 'systemd')][string]$ProcessManager,
        [Parameter()][string[]]$SharedPaths = @(),
        [Parameter()][string]$EnvKeysBlock = ''
    )

    $sharedDir = "$RemoteRoot/$AppName/shared"
    $sharedBlock = ''
    foreach ($sp in @($SharedPaths)) {
        $sharedBlock += @"

if [ ! -e "$sharedDir/$sp" ]; then echo "SHARED:${sp}:missing"
elif [ -f "$sharedDir/$sp" ]; then { [ -s "$sharedDir/$sp" ] && echo "SHARED:${sp}:ok"; } || echo "SHARED:${sp}:empty"
elif [ -n "`$(find "$sharedDir/$sp" -type f -size +0c -print -quit 2>/dev/null)" ]; then echo "SHARED:${sp}:ok"
else echo "SHARED:${sp}:empty"; fi
"@
    }

    return @"
#!/bin/bash
# Version actual (symlink current)
if [ -L "$RemoteRoot/$AppName/current" ]; then
    CURRENT=`$(readlink "$RemoteRoot/$AppName/current" | xargs basename)
    echo "CURRENT:`$CURRENT"
else
    echo "CURRENT:none"
fi

# Release destino ya existe?
if [ -d "$RemoteRoot/$AppName/releases/$Release" ]; then
    echo "RELEASE:exists"
else
    echo "RELEASE:new"
fi

# Estado del servicio
$(New-NodeServiceProbeScript -ProcessManager $ProcessManager -AppName $AppName)
$sharedBlock
$EnvKeysBlock
"@
}
