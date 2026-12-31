# PublishHelpers.ps1
# Funciones helper compartidas para despliegues y publicación remota

<#
.SYNOPSIS
Extrae un valor de un archivo YAML simple.

.DESCRIPTION
Busca una clave en formato "key: value" y retorna el valor sin comillas.
No es un parser YAML completo, solo para casos simples.

.PARAMETER Content
Array de líneas del archivo YAML.

.PARAMETER Key
Nombre de la clave a buscar.

.EXAMPLE
Get-YamlValue $content 'name'
#>
function Get-YamlValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string[]]$Content,
        
        [Parameter(Mandatory=$true)]
        [string]$Key
    )
    
    $line = $Content | Where-Object { $_ -match "^\s*$Key\s*:" } | Select-Object -First 1
    if (-not $line) { return $null }
    
    $value = ($line -replace "^\s*$Key\s*:\s*", '').Trim()
    $value = $value -replace '^["'']|["'']$', ''  # Remover comillas
    return $value
}

<#
.SYNOPSIS
Normaliza el basePath de un API para construir URLs.

.DESCRIPTION
Garantiza slash inicial y elimina slashes finales. Una cadena vacia o "/"
retorna vacio (la URL resultante queda en la raiz, retrocompatible con
APIs que exponen /health sin basePath).

.PARAMETER BasePath
basePath declarado, p. ej. "api/v1" o "/api/v1/".

.EXAMPLE
Format-ApiBasePath -BasePath 'api/v1'   # => '/api/v1'
Format-ApiBasePath -BasePath '/api/v1/' # => '/api/v1'
Format-ApiBasePath -BasePath ''         # => ''
#>
function Format-ApiBasePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$false)]
        [AllowEmptyString()]
        [string]$BasePath = ''
    )

    $value = $BasePath.Trim().TrimEnd('/')
    if (-not $value) { return '' }
    if (-not $value.StartsWith('/')) { $value = "/$value" }
    return $value
}

<#
.SYNOPSIS
Resuelve el basePath efectivo del API segun la precedencia del ecosistema.

.DESCRIPTION
Precedencia (single source of truth primero):
  1. package.json -> "modularApi": { "basePath": "..." }  (convencion modular_api)
  2. publish.yaml -> api.basePath                          (override explicito)
  3. "" (raiz)                                             (retrocompatible)
El valor retornado ya viene normalizado por Format-ApiBasePath.

.PARAMETER PackageJson
Objeto de package.json ya parseado (ConvertFrom-Json).

.PARAMETER PublishConfig
Objeto de publish.yaml ya parseado (ConvertFrom-Yaml).

.EXAMPLE
$apiBasePath = Resolve-ApiBasePath -PackageJson $pkg -PublishConfig $deployConfig
#>
function Resolve-ApiBasePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$false)]
        $PackageJson,

        [Parameter(Mandatory=$false)]
        $PublishConfig
    )

    $raw = ''
    if ($PackageJson -and $PackageJson.modularApi -and $PackageJson.modularApi.basePath) {
        $raw = [string]$PackageJson.modularApi.basePath
    }
    elseif ($PublishConfig -and $PublishConfig.api -and $PublishConfig.api.basePath) {
        $raw = [string]$PublishConfig.api.basePath
    }

    return Format-ApiBasePath -BasePath $raw
}

<#
.SYNOPSIS
Resuelve la ruta del archivo de configuracion de despliegue del proyecto.

.DESCRIPTION
Busca publish.yaml (nombre actual, coherente con el cmdlet Publish-NodeApi) y,
si no existe, cae al nombre anterior deploy.yaml marcandolo como legacy para
que el caller emita el aviso de deprecacion.

.PARAMETER ProjectRoot
Directorio raiz del proyecto.

.EXAMPLE
$cfg = Resolve-PublishConfigPath -ProjectRoot (Get-Location).Path
if (-not $cfg.Path) { throw "..." }
if ($cfg.IsLegacy) { Deny-DeprecatedUsage -Cmdlet $c -What 'deploy.yaml' -UseInstead 'publish.yaml' -Since '6.0.0' }
#>
function Resolve-PublishConfigPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$ProjectRoot
    )

    $publishPath = Join-Path $ProjectRoot 'publish.yaml'
    if (Test-Path $publishPath) {
        return @{ Path = $publishPath; IsLegacy = $false }
    }

    $legacyPath = Join-Path $ProjectRoot 'deploy.yaml'
    if (Test-Path $legacyPath) {
        return @{ Path = $legacyPath; IsLegacy = $true }
    }

    return @{ Path = $null; IsLegacy = $false }
}

<#
.SYNOPSIS
Lee un archivo .env y extrae todas las variables de entorno.

.DESCRIPTION
Parsea un archivo .env ignorando comentarios y líneas vacías.
Retorna un hashtable con las variables y extrae PORT si existe.

.PARAMETER Path
Ruta al archivo .env.

.PARAMETER DefaultPort
Puerto por defecto si no se encuentra PORT en .env (default: 8080).

.EXAMPLE
$config = Read-DotEnv "D:\proyecto\.env"
$envVars = $config.Env
$port = $config.Port
#>
function Read-DotEnv {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$Path,
        
        [Parameter()]
        [int]$DefaultPort = 8080
    )
    
    $env = @{}
    $port = $DefaultPort
    
    if (-not (Test-Path $Path)) {
        return @{ Env = $env; Port = $port }
    }
    
    Get-Content $Path | Where-Object { $_ -and ($_ -notmatch '^\s*#') } | ForEach-Object {
        if ($_ -match '^\s*([^=]+)\s*=\s*(.*)$') {
            $key = $Matches[1].Trim()
            $value = $Matches[2].Trim()
            
            # Remover comillas exteriores
            if ($value -match '^["''](.+)["'']$') {
                $value = $Matches[1]
            }
            
            $env[$key] = $value
            
            # Extraer PORT si es numérico
            if ($key -eq 'PORT' -and $value -match '^\d+$') {
                $port = [int]$value
            }
        }
    }
    
    return @{ 
        Env = $env
        Port = $port
    }
}

<#
.SYNOPSIS
Valida y obtiene una distribución WSL disponible.

.DESCRIPTION
Verifica que WSL esté instalado, busca la distro preferida o hace fallback
a la primera distro Ubuntu disponible.

.PARAMETER Preferred
Nombre de la distro preferida (default: "Ubuntu").

.EXAMPLE
$distro = Get-ValidWSLDistro -Preferred "Ubuntu"
#>
function Get-ValidWSLDistro {
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$Preferred = "Ubuntu"
    )
    
    # Verificar que wsl.exe existe
    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
        throw "wsl.exe no está disponible en PATH. Habilita WSL en Windows. Ejecuta 'wsl -l -v' para comprobar."
    }
    
    # Obtener listado de distros instaladas
    $wslListRaw = & wsl.exe --list --quiet 2>&1
    $distros = $wslListRaw -replace '\p{C}', '' -split '\r?\n' | 
               ForEach-Object { $_.Trim() } |
               Where-Object { $_ -ne '' }
    
    if (-not $distros -or $distros.Count -eq 0) {
        throw "No hay distribuciones WSL instaladas. Instala una con: wsl --install -d $Preferred"
    }
    
    # Verificar si la preferida existe
    if ($distros -contains $Preferred) {
        return $Preferred
    }
    
    # Fallback a cualquier Ubuntu
    $ubuntu = $distros | Where-Object { $_ -like 'Ubuntu*' } | Select-Object -First 1
    if ($ubuntu) {
        Write-Host "Advertencia: distro '$Preferred' no encontrada. Usando '$ubuntu' (fallback)." -ForegroundColor Yellow
        return $ubuntu
    }
    
    # Si no hay Ubuntu, fallar con información útil
    $available = $distros -join ', '
    throw "Distro '$Preferred' no encontrada. Distros instaladas: $available. Instala la correcta con: wsl --install -d $Preferred"
}

<#
.SYNOPSIS
Construye el string de variables de entorno para PM2.

.DESCRIPTION
Convierte un hashtable de variables de entorno en una cadena de parámetros
--env KEY='VALUE' para PM2, escapando comillas correctamente.

.PARAMETER EnvVars
Hashtable con las variables de entorno.

.EXAMPLE
$envString = New-PM2EnvString $EnvVars
# Resultado: "--env PORT='4321' --env DB_HOST='localhost' ..."
#>
function New-PM2EnvString {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [hashtable]$EnvVars
    )
    
    if ($EnvVars.Count -eq 0) {
        return ""
    }
    
    $parts = @()
    foreach ($key in $EnvVars.Keys) {
        $value = $EnvVars[$key]
        # Escapar comillas simples para bash
        $escapedValue = $value -replace "'", "'\\''"
        $parts += "--env $key='$escapedValue'"
    }
    
    return $parts -join " "
}

<#
.SYNOPSIS
Crea un archivo temporal con contenido UTF-8 sin BOM y line endings Unix.

.DESCRIPTION
Helper para crear scripts bash temporales desde PowerShell asegurando
la codificación correcta (UTF-8 sin BOM, LF line endings).

.PARAMETER Content
Contenido del archivo.

.PARAMETER Prefix
Prefijo para el nombre del archivo temporal (default: "psdevops_").

.EXAMPLE
$tmpFile = New-UnixTempFile -Content $scriptContent -Prefix "build_"
#>
function New-UnixTempFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$Content,
        
        [Parameter()]
        [string]$Prefix = "psdevops_"
    )
    
    # Normalizar a LF
    $unixContent = $Content -replace "`r`n", "`n" -replace "`r", "`n"
    
    # Crear archivo temporal
    $tmpPath = [IO.Path]::Combine([IO.Path]::GetTempPath(), "${Prefix}{0}.sh" -f ([guid]::NewGuid().ToString()))
    
    # Escribir como UTF-8 sin BOM
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($tmpPath, $unixContent, $utf8NoBom)
    
    return $tmpPath
}

<#
.SYNOPSIS
Ejecuta un script bash en el servidor remoto vía SSH.

.DESCRIPTION
Sube un script temporal al servidor remoto, lo ejecuta y lo elimina.
Maneja correctamente la codificación y limpieza de archivos temporales.

.PARAMETER ScriptContent
Contenido del script bash a ejecutar.

.PARAMETER User
Usuario SSH.

.PARAMETER IP
IP del servidor.

.PARAMETER Port
Puerto SSH.

.PARAMETER KeyPath
Ruta a la clave privada SSH.

.PARAMETER ScriptPrefix
Prefijo para el archivo temporal (default: "psdevops_remote_").

.EXAMPLE
Invoke-RemoteScript -ScriptContent $installScript -User "user" -IP "192.168.1.1" -Port 22 -KeyPath "~/.ssh/id_rsa"
#>
<#
.SYNOPSIS
Compone el mensaje de un fallo de transferencia remota, incluyendo lo que dijo el comando.

.DESCRIPTION
Existe porque el modulo lanzaba solo el codigo de salida: "Error al subir tarball (scp exit:
255)". El 255 es el codigo con el que ssh reporta SUS errores, y cubre causas con remedios
opuestos --una conexion cortada, una clave no autorizada, una ruta muerta, una host key
cambiada--. scp habia dicho cual era, y el 'Out-Null' se lo comia.
#>
function New-RemoteTransferError {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)][string]$Descripcion,
        [Parameter(Mandatory = $true)][int]$ExitCode,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()]$Salida
    )

    $lineas = @($Salida) | ForEach-Object { "$_".TrimEnd() } | Where-Object { $_ -match '\S' }

    $detalle = if ($lineas.Count) { ($lineas -join "`n  ") } else { "(el comando no dijo nada)" }

    # El 255 es el que mas confunde: no es un problema del archivo ni del destino, es ssh
    # diciendo que no pudo establecer la sesion. Decirlo ahorra buscar en el sitio equivocado.
    $nota = if ($ExitCode -eq 255) {
        "`n  255 es el codigo de ssh: no pudo establecer la conexion. El archivo y la ruta no son la causa."
    } else { "" }

    return "Error al transferir $Descripcion (exit $ExitCode):`n  $detalle$nota"
}

<#
.SYNOPSIS
Copia un archivo al servidor por scp, y falla diciendo por que.
#>
function Invoke-RemoteCopy {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$LocalPath,
        [Parameter(Mandatory = $true)][string]$RemotePath,
        [Parameter(Mandatory = $true)][string]$User,
        [Parameter(Mandatory = $true)][string]$IP,
        [Parameter(Mandatory = $true)]$Port,
        [Parameter(Mandatory = $true)][string]$KeyPath,
        [Parameter()][string]$Descripcion = 'el archivo'
    )

    $salida = & scp -i $KeyPath -P $Port $LocalPath "$($User)@$($IP):$RemotePath" 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw (New-RemoteTransferError -Descripcion $Descripcion -ExitCode $LASTEXITCODE -Salida $salida)
    }
}

function Invoke-RemoteScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$ScriptContent,
        
        [Parameter(Mandatory=$true)]
        [string]$User,
        
        [Parameter(Mandatory=$true)]
        [string]$IP,
        
        [Parameter(Mandatory=$true)]
        [int]$Port,
        
        [Parameter(Mandatory=$true)]
        [string]$KeyPath,
        
        [Parameter()]
        [string]$ScriptPrefix = "psdevops_remote_"
    )
    
    $tmpLocal = New-UnixTempFile -Content $ScriptContent -Prefix $ScriptPrefix
    
    try {
        $remoteName = [IO.Path]::GetFileName($tmpLocal)
        $remotePath = "/tmp/$remoteName"
        
        Invoke-RemoteCopy -LocalPath $tmpLocal -RemotePath $remotePath `
                          -User $User -IP $IP -Port $Port -KeyPath $KeyPath `
                          -Descripcion 'el script al servidor remoto'

        # Ejecutar y eliminar (capturar salida completa)
        # IMPORTANTE: stderr (warnings) no son errores, solo el exit code != 0
        $remoteCmd = "bash $remotePath ; rc=`$?; rm -f $remotePath; exit `$rc"
        $ErrorActionPreference = 'Continue'  # Permitir stderr sin detener
        $output = & ssh -i $KeyPath -p $Port "$($User)@$($IP)" $remoteCmd 2>&1
        $exitCode = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'  # Restaurar
        
        # Siempre mostrar salida (incluye warnings y mensajes informativos)
        if ($output) {
            $output | ForEach-Object { 
                $line = $_.ToString()
                # Colorear warnings en amarillo, errores en rojo, resto normal
                if ($line -match '^WARNING:') {
                    Write-Host $line -ForegroundColor Yellow
                } elseif ($line -match '^ERROR:') {
                    Write-Host $line -ForegroundColor Red
                } else {
                    Write-Host $line
                }
            }
        }
        
        return $exitCode
    }
    finally {
        Remove-Item -LiteralPath $tmpLocal -ErrorAction SilentlyContinue
    }
}

<#
.SYNOPSIS
Ejecuta un script bash remoto y DEVUELVE su salida, en vez de imprimirla.

.DESCRIPTION
Invoke-RemoteScript está hecho para scripts que actúan: imprime lo que el servidor dice y
devuelve el código de salida. Un sondeo es lo contrario —su salida ES el resultado— y usarlo
para eso entrega un entero donde se esperaban líneas: el parser no encuentra nada y concluye
que el servidor no respondió, sobre un servidor perfectamente sano.

No imprime nada: quien llama decide qué mostrar. Los sondeos leen estado del servidor y su
salida cruda no le dice nada a nadie.

Devuelve las líneas. Con -WithExitCode devuelve un objeto con Lines y ExitCode: el código de ssh,
que es el del script o 255 si ssh no pudo conectar o se cortó. Lo pide quien no puede tomar una
salida a medias por una buena (el sondeo de procesos de Publish-NodeApi, ADR 0027).
#>
function Invoke-RemoteScriptCapture {
    [CmdletBinding()]
    [OutputType([string[]], [pscustomobject])]
    param(
        [Parameter(Mandatory = $true)][string]$ScriptContent,
        [Parameter(Mandatory = $true)][string]$User,
        [Parameter(Mandatory = $true)][string]$IP,
        [Parameter(Mandatory = $true)][int]$Port,
        [Parameter(Mandatory = $true)][string]$KeyPath,
        [Parameter()][string]$ScriptPrefix = "psdevops_probe_",
        [Parameter()][switch]$WithExitCode
    )

    $tmpLocal = New-UnixTempFile -Content $ScriptContent -Prefix $ScriptPrefix

    try {
        $remoteName = [IO.Path]::GetFileName($tmpLocal)
        $remotePath = "/tmp/$remoteName"

        Invoke-RemoteCopy -LocalPath $tmpLocal -RemotePath $remotePath `
                          -User $User -IP $IP -Port $Port -KeyPath $KeyPath `
                          -Descripcion 'el sondeo al servidor remoto'

        $remoteCmd = "bash $remotePath ; rc=`$?; rm -f $remotePath; exit `$rc"
        $ErrorActionPreference = 'Continue'   # stderr no es un error: es un dato del sondeo
        $output = & ssh -i $KeyPath -p $Port "$($User)@$($IP)" $remoteCmd 2>&1
        $exitCode = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'

        $lines = @($output | ForEach-Object { "$_" })
        if ($WithExitCode) { return [pscustomobject]@{ Lines = $lines; ExitCode = $exitCode } }
        return $lines
    }
    finally {
        Remove-Item -LiteralPath $tmpLocal -ErrorAction SilentlyContinue
    }
}

<#
.SYNOPSIS
Carga un script bash externo y reemplaza placeholders.

.DESCRIPTION
Lee un archivo .sh desde el directorio scripts/, reemplaza variables
tipo __PLACEHOLDER__ con valores reales, y retorna el contenido procesado.

.PARAMETER ScriptName
Nombre del archivo de script (ej: "Healthcheck.sh").

.PARAMETER Placeholders
Hashtable con los valores a reemplazar. Keys deben incluir __ antes y después.

.EXAMPLE
$script = Get-BashScript -ScriptName "Healthcheck.sh" -Placeholders @{
    '__HEALTHURL__' = 'http://127.0.0.1:8080/health'
}
#>
function Get-BashScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)]
        [string]$ScriptName,
        
        [Parameter(Mandatory=$true)]
        [hashtable]$Placeholders
    )
    
    # Construir ruta al script
    $scriptPath = Join-Path $PSScriptRoot "scripts\$ScriptName"
    
    if (-not (Test-Path $scriptPath)) {
        throw "Script no encontrado: $scriptPath"
    }
    
    # Leer contenido
    $content = Get-Content $scriptPath -Raw
    
    # Reemplazar cada placeholder
    foreach ($key in $Placeholders.Keys) {
        $value = $Placeholders[$key]
        $content = $content -replace [regex]::Escape($key), $value
    }

    return $content
}

# ═══════════════════════════════════════════════════════════════════
# ADR 0003 — No-build runtime helpers (build:false / any Node API)
# ═══════════════════════════════════════════════════════════════════

<#
.SYNOPSIS
Resuelve el modo de runtime (build) y el entrypoint desde publish.yaml.

.DESCRIPTION
ADR 0003. Precedencia retrocompatible:
  - build:   runtime.build (si se declara) > $true (default, flujo TypeScript actual).
  - entrypoint: runtime.entrypoint (explicito) > 'dist/main.js' (build:true) > 'server.js' (build:false).
El entrypoint se normaliza quitando un './' inicial. Es la ruta relativa a la
release que ejecuta el proceso (current/<entrypoint>).

.PARAMETER PublishConfig
Objeto de publish.yaml ya parseado (ConvertFrom-Yaml) o hashtable equivalente.

.EXAMPLE
$rt = Resolve-NodeRuntime -PublishConfig $deployConfig
if (-not $rt.Build) { # saltar tsconfig/build, empaquetar fuente
}
#>
function Resolve-NodeRuntime {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        $PublishConfig
    )

    $runtime = if ($PublishConfig) { $PublishConfig.runtime } else { $null }

    $build = $true
    if ($runtime -and ($null -ne $runtime.build)) {
        $build = [bool]$runtime.build
    }

    $entrypoint = $null
    if ($runtime -and $runtime.entrypoint) {
        $entrypoint = [string]$runtime.entrypoint
    }
    if (-not $entrypoint) {
        $entrypoint = if ($build) { 'dist/main.js' } else { 'server.js' }
    }

    # Normalizar: quitar './' inicial y backslashes -> '/'
    $entrypoint = ($entrypoint -replace '\\', '/') -replace '^\./', ''

    # sharedPaths (ADR 0003): archivos/directorios que la app necesita en runtime pero
    # que NO estan versionados en git (secretos, claves, certs) y por tanto NO viajan en
    # el tarball (armado desde un clon de HEAD). Se stagean una vez en $REMOTE_ROOT/$NAME/shared/<path>
    # y el instalador los symlinkea dentro de cada release. Se normalizan como el entrypoint.
    $sharedPaths = @()
    if ($runtime -and $runtime.sharedPaths) {
        foreach ($p in @($runtime.sharedPaths)) {
            $norm = ((([string]$p) -replace '\\', '/') -replace '^\./', '').Trim().TrimEnd('/')
            if ($norm) { $sharedPaths += $norm }
        }
    }

    return @{
        Build       = $build
        Entrypoint  = $entrypoint
        SharedPaths = $sharedPaths
    }
}


<#
.SYNOPSIS
Lanza un error de deprecación con la información necesaria para migrar (ADR 0012).

.DESCRIPTION
Una deprecación falla; no avisa y continúa. Un aviso que sigue funcionando perpetúa la deuda,
porque nadie migra lo que no le impide trabajar, y acaba leyéndose como ruido de fondo.

Este helper es la única vía de producir ese error, para que ningún mensaje quede a criterio de
quien escribe el `throw`. El mensaje debe bastar para migrar sin abrir la documentación: qué se
usó, desde cuándo está retirado, qué usar en su lugar y dónde corregirlo.

.PARAMETER Cmdlet
Nombre del cmdlet que rechaza el uso. Va primero para que el error diga de dónde salió.

.PARAMETER What
El elemento deprecado, tal como el usuario lo escribió ('-Publish', 'MACSS_DEPLOY_SERVER').

.PARAMETER UseInstead
El reemplazo exacto.

.PARAMETER Since
Versión en la que se retiró.

.PARAMETER Where
Archivo donde hay que hacer la corrección. Opcional.

.PARAMETER Detail
Una línea extra de contexto. Opcional.

.PARAMETER Reference
ADR u origen de la decisión. Opcional.

.EXAMPLE
Deny-DeprecatedUsage -Cmdlet 'Publish-NodeApi' -What 'MACSS_DEPLOY_SERVER' `
    -UseInstead 'MACSS_DEPLOY_SSH_ALIAS' -Since '6.0.0' -Where '.env.production' -Reference 'ADR 0010'
#>
function Deny-DeprecatedUsage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Cmdlet,

        [Parameter(Mandatory = $true)]
        [string]$What,

        [Parameter(Mandatory = $true)]
        [string]$UseInstead,

        [Parameter(Mandatory = $true)]
        [string]$Since,

        [Parameter()]
        [string]$Where,

        [Parameter()]
        [string]$Detail,

        [Parameter()]
        [string]$Reference
    )

    $lines = @("${Cmdlet}: '$What' se retiró en $Since.")
    if ($Where) {
        $lines += "  Use '$UseInstead' en su lugar, en '$Where'."
    } else {
        $lines += "  Use '$UseInstead' en su lugar."
    }
    if ($Detail)    { $lines += "  $Detail" }
    if ($Reference) { $lines += "  Ver $Reference." }

    throw ($lines -join [Environment]::NewLine)
}

<#
.SYNOPSIS
Resuelve el alias SSH de destino desde el env file (ADR 0004, ADR 0010).

.DESCRIPTION
Concentra el patrón que ADR 0004 fijó y que hasta 6.0.0 cada cmdlet resolvía por su cuenta: el
destino sale de `MACSS_DEPLOY_SSH_ALIAS` en el env file gitignored elegido con `-EnvFile`, nunca
de un archivo versionado. Un alias SSH es machine-local; versionarlo hace que el repo no sea
portable y obliga a editar un archivo del repo para cambiar de entorno.

Lo consumen los tres cmdlets cuyo destino es una máquina a la que se salta: `Publish-NodeApi`,
`Publish-FlutterWeb` y `Publish-DockerStack`. Los de base de datos no lo usan: su destino es un
endpoint de red, no un host al que saltar (ADR 0011).

Los mecanismos deprecados **fallan**, no se aceptan (ADR 0012). Y fallan también cuando coexisten
con la clave nueva: tener las dos es justo el estado ambiguo que hay que eliminar.

.PARAMETER ProjectRoot
Raíz del proyecto donde se busca el env file.

.PARAMETER EnvFile
Env file que selecciona el entorno. Por defecto '.env': producción siempre es explícita.

.PARAMETER LegacyServer
Valor de 'server:' leído del archivo versionado, si lo hubiera. Su sola presencia es un error;
se recibe para poder nombrarlo en el mensaje de migración.

.PARAMETER Cmdlet
Nombre del cmdlet que llama, para que el error diga de dónde salió.
#>
<#
.SYNOPSIS
Decide de dónde sale el destino del despliegue: del entorno o del env file.

.DESCRIPTION
La precedencia es la de dotenv (ADR 0011 del handbook): **el entorno del proceso gana sobre el
archivo**. Ninguna implementación de dotenv sobrescribe una variable que ya existe en el
proceso; el archivo es un default para cuando el entorno no dijo nada.

Es lo que permite que un runner de CI aporte su destino sin materializar un archivo para leerlo
de vuelta. Tras `actions/checkout` no hay env file --está gitignoreado-- y escribirlo desde el
workflow es exactamente lo contrario de lo que la práctica dotenv resuelve.

Está separada del I/O para que la regla sea comprobable sin proyecto ni variables de sesión.
#>
function Resolve-DeployTargetSource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$FromFile,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$FromProcess,
        [Parameter(Mandatory = $true)][string]$EnvFile
    )

    $archivo = "$FromFile".Trim()
    $proceso = "$FromProcess".Trim()

    if ($proceso) {
        # Que el entorno gane en silencio sobre un archivo que dice otra cosa es el accidente a
        # evitar: quien lea la salida tiene que poder ver que habia un conflicto.
        $texto = if ($archivo -and $archivo -ne $proceso) {
            "$proceso  (variable de entorno MACSS_DEPLOY_SSH_ALIAS; '$EnvFile' declara '$archivo' y se ignora)"
        } else {
            "$proceso  (variable de entorno MACSS_DEPLOY_SSH_ALIAS)"
        }
        return [pscustomobject]@{ Alias = $proceso; Origin = 'entorno'; Text = $texto }
    }

    if ($archivo) {
        return [pscustomobject]@{ Alias = $archivo; Origin = 'archivo'; Text = "$archivo  (desde '$EnvFile')" }
    }

    return [pscustomobject]@{ Alias = ''; Origin = 'ninguno'; Text = "sin destino" }
}

function Resolve-DeployTargetFromEnv {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter()]
        [string]$EnvFile = '.env',

        [Parameter()]
        [string]$LegacyServer,

        [Parameter(Mandatory = $true)]
        [string]$Cmdlet
    )

    $envPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) {
        $EnvFile
    } else {
        Join-Path $ProjectRoot $EnvFile
    }

    $vars = @{}
    if (Test-Path -LiteralPath $envPath) {
        $vars = (Read-DotEnv -Path $envPath).Env
    }

    $enArchivo = if ($vars['MACSS_DEPLOY_SSH_ALIAS']) { "$($vars['MACSS_DEPLOY_SSH_ALIAS'])".Trim() } else { '' }
    $enProceso = "$($env:MACSS_DEPLOY_SSH_ALIAS)".Trim()

    $fuente = Resolve-DeployTargetSource -FromFile $enArchivo -FromProcess $enProceso -EnvFile $EnvFile
    $alias  = $fuente.Alias

    # La clave vieja se comprueba en los dos origenes: si solo se mirara el archivo, un runner
    # podria exportar el nombre viejo y quedarse sin destino sin entender por que.
    $legacy = if ($vars['MACSS_DEPLOY_SERVER']) { "$($vars['MACSS_DEPLOY_SERVER'])".Trim() } else { '' }
    if (-not $legacy) { $legacy = "$($env:MACSS_DEPLOY_SERVER)".Trim() }

    # Los deprecados se comprueban ANTES de resolver: si el env trae la clave nueva y ademas
    # arrastra la vieja, el estado es ambiguo y resolverlo en silencio dejaria archivos a medio
    # migrar sin que nadie se entere.
    if ($legacy) {
        Deny-DeprecatedUsage -Cmdlet $Cmdlet -What 'MACSS_DEPLOY_SERVER' `
            -UseInstead 'MACSS_DEPLOY_SSH_ALIAS' -Since '6.0.0' -Where $EnvFile `
            -Detail 'El valor no cambia: sigue siendo el alias de ~/.ssh/config.' `
            -Reference 'ADR 0010'
    }

    if ($LegacyServer) {
        Deny-DeprecatedUsage -Cmdlet $Cmdlet -What "server: en el archivo versionado" `
            -UseInstead 'MACSS_DEPLOY_SSH_ALIAS' -Since '6.0.0' -Where $EnvFile `
            -Detail "Mueva el valor '$LegacyServer' al env file y borre la clave 'server' del archivo versionado." `
            -Reference 'ADR 0010'
    }

    if (-not $alias) {
        # Se nombran los DOS origenes: decirle a alguien que le falta una clave en un archivo
        # que no puede existir --gitignoreado, y esto es un runner-- lo manda por el camino
        # equivocado.
        throw "${Cmdlet}: no hay destino de despliegue. Falta 'MACSS_DEPLOY_SSH_ALIAS' en '$EnvFile' " +
              "y tampoco esta en el entorno. Agregue 'MACSS_DEPLOY_SSH_ALIAS=<alias de ~/.ssh/config>' " +
              "a ese archivo, o expórtelo como variable de entorno (asi lo hace un runner de CI)."
    }

    # El origen se imprime SIEMPRE (ADR 0011 del handbook). Sin esto, una variable exportada y
    # olvidada en una sesion redirige un despliegue sin que nadie lo vea, y eso seria peor que
    # el problema que la precedencia resuelve.
    Write-Host "  Destino:    $($fuente.Text)" -ForegroundColor Cyan

    return $alias
}

<#
.SYNOPSIS
Resuelve el nombre de la base SQL Server desde el `.sqlproj` (ADR 0011).

.DESCRIPTION
El nombre de la base no es *dónde* despliegas: es *qué* despliegas. Por eso vive en el archivo de
proyecto versionado y no en el env file, que existe para expresar diferencias entre entornos. La
medición que motivó la decisión: `DB_NAME` era idéntico en `.env` y `.env.production` en todos los
repos de la organización — identidad duplicada, no configuración.

`DB_NAME` sobrevive como **override explícito**, por las DB Tier-1 desechables (`dev_<nombre>`),
donde el mismo dacpac se publica a una base con otro nombre. Derivar a secas eliminaría ese flujo.

Dos usos de `DB_NAME` se rechazan:

- **Redundante** (repite el nombre del proyecto): duplicación muerta, se pide borrarla.
- **Difiere solo en mayúsculas**: en una collation case-insensitive da igual; en una
  case-sensitive, no. El cmdlet no elige — adivinar sería cambiar el objetivo de un despliegue de
  producción en silencio.

.OUTPUTS
PSCustomObject con Name (el objetivo real), ProjectName (lo que declara el .sqlproj) e IsOverride.
#>
function Resolve-SqlDbIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter()]
        [string]$EnvFile = '.env'
    )

    $proj = Get-ChildItem -LiteralPath $ProjectRoot -Filter '*.sqlproj' -File -ErrorAction SilentlyContinue |
            Select-Object -First 1
    if (-not $proj) {
        throw "No se encontró ningún archivo .sqlproj en '$ProjectRoot'. Ejecute este cmdlet desde el directorio del SQL Project."
    }

    $content = Get-Content -LiteralPath $proj.FullName -Raw -Encoding UTF8
    $projectName = ''
    if ($content -match '<Name>\s*([^<]+?)\s*</Name>') { $projectName = $Matches[1].Trim() }

    if (-not $projectName) {
        throw "'$($proj.Name)' no declara <Name>. La identidad de la base se lee de ahí (ADR 0011): " +
              "agregue <Name>NombreDeLaBase</Name> dentro de su PropertyGroup."
    }

    $envPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $ProjectRoot $EnvFile }
    $override = ''
    if (Test-Path -LiteralPath $envPath) {
        $vars = (Read-DotEnv -Path $envPath).Env
        if ($vars['DB_NAME']) { $override = "$($vars['DB_NAME'])".Trim() }
    }

    if ($override) {
        if ($override -ceq $projectName) {
            throw "'$($proj.Name)' ya declara la base como '$projectName'. Borre 'DB_NAME' de '$EnvFile': " +
                  "el nombre se lee del .sqlproj y tenerlo en dos sitios los deja divergir (ADR 0011)."
        }

        if ($override -ieq $projectName) {
            throw "Conflicto de mayúsculas entre el proyecto y el env, y la diferencia importa en una " +
                  "collation case-sensitive. '$($proj.Name)' declara <Name>$projectName</Name>; '$EnvFile' " +
                  "declara DB_NAME=$override. Si el nombre real de la base es '$override', corrija <Name> " +
                  "en el .sqlproj; si es '$projectName', borre DB_NAME. No se elige por usted (ADR 0011)."
        }

        return [pscustomobject]@{
            Name        = $override
            ProjectName = $projectName
            IsOverride  = $true
        }
    }

    return [pscustomobject]@{
        Name        = $projectName
        ProjectName = $projectName
        IsOverride  = $false
    }
}

<#
.SYNOPSIS
Resuelve el nombre de la base PostgreSQL desde `pgschema.yaml` (ADR 0011).

.DESCRIPTION
Misma frontera que en SQL Server: identidad en el archivo de proyecto versionado, conexión en el
env file gitignored. `pgschema` no produce un artefacto compilado que cargue identidad como el
dacpac, pero la identidad no necesita un binario: necesita un lugar versionado, y `pgschema.yaml`
ya lo es.

`PGDATABASE` en el env **falla**. No hay override aquí: si aparece un caso Tier-1 en PostgreSQL se
decidirá entonces, con el caso delante.

.OUTPUTS
PSCustomObject con Name.
#>
function Resolve-PgDbIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter()]
        [string]$EnvFile = '.env'
    )

    $yamlPath = Join-Path $ProjectRoot 'pgschema.yaml'
    if (-not (Test-Path -LiteralPath $yamlPath)) {
        throw "No se encontró pgschema.yaml en '$ProjectRoot'. Ejecute 'Invoke-PgSchema -Init' primero."
    }

    # El deprecado se comprueba antes de leer el yaml: si estan los dos, el estado es ambiguo.
    $envPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $ProjectRoot $EnvFile }
    if (Test-Path -LiteralPath $envPath) {
        $vars = (Read-DotEnv -Path $envPath).Env
        if ($vars['PGDATABASE']) {
            Deny-DeprecatedUsage -Cmdlet 'Invoke-PgSchema' -What 'PGDATABASE' `
                -UseInstead 'database:' -Since '6.0.0' -Where 'pgschema.yaml' `
                -Detail "El nombre de la base es identidad del proyecto, no configuracion de entorno: mueva el valor a 'database:' en pgschema.yaml y borrelo de '$EnvFile'." `
                -Reference 'ADR 0011'
        }
    }

    $yaml = Get-Content -LiteralPath $yamlPath -Raw -Encoding UTF8
    $name = ''
    if ($yaml -match '(?m)^\s*database\s*:\s*(.+?)\s*$') {
        $name = $Matches[1].Trim().Trim("'", '"')
    }

    if (-not $name) {
        throw "pgschema.yaml no declara 'database:'. La identidad de la base se lee de ahí (ADR 0011): " +
              "agregue 'database: <nombre>' al inicio del archivo."
    }

    return [pscustomobject]@{ Name = $name }
}

<#
.SYNOPSIS
Quita del contenido del env las claves deploy-time (MACSS_DEPLOY_*) antes de subirlo (ADR 0004).

.DESCRIPTION
Las claves `MACSS_DEPLOY_*` son metadato de despliegue (p.ej. el destino), no config runtime
de la app. Se leen localmente pero NO deben viajar al env de la app en el servidor. Filtra por
linea, preservando comentarios, lineas vacias y el resto de claves tal cual (orden y valores
intactos). Solo elimina claves cuyo NOMBRE empieza con `MACSS_DEPLOY_`.

.PARAMETER Lines
Lineas del env file (Get-Content, sin -Raw).

.EXAMPLE
$clean = Remove-DeployOnlyEnvKeys -Lines (Get-Content $envFile)
#>
function Remove-DeployOnlyEnvKeys {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]]$Lines
    )

    return @($Lines | Where-Object { $_ -notmatch '^\s*MACSS_DEPLOY_[A-Za-z0-9_]*\s*=' })
}

<#
.SYNOPSIS
Asegura que un env file declare MACSS_DEPLOY_SSH_ALIAS (ADR 0004), idempotente.

.DESCRIPTION
Usado por -Init. Si el archivo no existe lo crea con una plantilla mínima (incluye
MACSS_DEPLOY_SSH_ALIAS=, PORT, NODE_ENV). Si existe pero no tiene la clave, la agrega al final.
Si ya la tiene, no toca nada. Retorna 'created' | 'appended' | 'exists'.

.PARAMETER Path
Ruta del env file.

.PARAMETER EnvLabel
Etiqueta para el comentario del archivo nuevo (p.ej. 'producción'). Opcional.

.EXAMPLE
Add-EnvDeployKey -Path (Join-Path $cwd '.env') -EnvLabel 'default (dev/pre-prod)'
#>
function Add-EnvDeployKey {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [string]$EnvLabel = '',

        # Siembra además PORT y NODE_ENV. Solo tiene sentido para una API Node: en una web
        # estática nadie las lee, y PORT confunde porque el puerto de nginx vive en publish.yaml.
        [Parameter(Mandatory = $false)]
        [switch]$NodeDefaults,

        # Siembra solo PORT (sin NODE_ENV): para una API que no es Node (Publish-DartApi).
        [Parameter(Mandatory = $false)]
        [switch]$PortDefault
    )

    $keyComment = '# Destino del despliegue: alias de ~/.ssh/config (config local, per-máquina).'

    if (-not (Test-Path $Path)) {
        $header = if ($EnvLabel) { "# Env file — $EnvLabel." } else { '# Env file.' }
        $runtimeKeys = if ($NodeDefaults) { "`nPORT=8080`nNODE_ENV=production" } elseif ($PortDefault) { "`nPORT=8080" } else { '' }
        $tpl = @"
$header Se copia al servidor como .env del release
# (sin las claves MACSS_DEPLOY_*). NO versionar (está en .gitignore).

$keyComment
MACSS_DEPLOY_SSH_ALIAS=
$runtimeKeys
"@
        Set-Content -Path $Path -Value $tpl -Encoding UTF8
        return 'created'
    }

    $content = Get-Content $Path -Raw
    if ($content -match '(?m)^\s*MACSS_DEPLOY_SSH_ALIAS\s*=') {
        return 'exists'
    }

    $sep = if ($content -and -not $content.EndsWith("`n")) { "`n" } else { '' }
    Add-Content -Path $Path -Value "$sep`n$keyComment`nMACSS_DEPLOY_SSH_ALIAS="
    return 'appended'
}

<#
.SYNOPSIS
Compone el identificador de release: v{version}+{shortSha} (ADR 0003).

.DESCRIPTION
Toma la version de package.json (descartando cualquier build metadata previo tras '+')
y le adjunta el sha corto de git para identificar univocamente cada despliegue, incluso
cuando la version de package.json es estatica.

.EXAMPLE
Get-ReleaseId -Version '1.0.0' -ShortSha 'abc1234'   # => v1.0.0+abc1234
#>
function Get-ReleaseId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Version,

        [Parameter(Mandatory = $true)]
        [string]$ShortSha
    )

    $baseVersion = ($Version -split '\+')[0]
    return "v$baseVersion+$ShortSha"
}

<#
.SYNOPSIS
Indica si el arbol de trabajo de git esta limpio (ADR 0003).

.DESCRIPTION
En modo build:false el tarball se arma desde HEAD (un clon del commit), asi que un arbol
sucio desplegaria algo distinto de lo que se ve. Este guard permite que -Apply exija
un arbol limpio (salvo -AllowDirty). Retorna $true si no hay cambios pendientes.

.PARAMETER Path
Directorio dentro del repo git a inspeccionar.

.EXAMPLE
if (-not (Test-CleanWorktree -Path $cwd)) { throw "Commit or use -AllowDirty" }
#>
function Test-CleanWorktree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    # Acotado al subarbol de $Path con el pathspec '-- .': en un monorepo,
    # Publish-NodeApi corre desde el subdir del componente (p. ej. code/api) y el
    # guard NO debe bloquearse por cambios sin commitear en OTROS componentes
    # (code/db, code/app, docs...). Cuando $Path es la raiz del repo, '-- .'
    # abarca todo el repo => comportamiento identico al anterior.
    $status = & git -C $Path status --porcelain -- . 2>$null
    return [string]::IsNullOrWhiteSpace(($status | Out-String))
}

<#
.SYNOPSIS
Identificador de release v{version}+{shortSha}, con la regla del arbol sucio (ADR 0003, ADR 0022).

.DESCRIPTION
Criterio comun a los cmdlets que arman el artefacto con lo que hay en disco (Publish-DartApi,
Publish-StaticWeb): el release se identifica por el commit, asi que un arbol con cambios sin
commitear daria un release cuyo sha no describe lo desplegado.

  - Arbol limpio:        v1.2.3+abc1234
  - Arbol sucio:         falla, salvo -AllowDirty: v1.2.3+abc1234-dirty
  - Sin repositorio git: v1.2.3

-Lenient (para -Plan) no falla: marca el release como -dirty y sigue, porque un plan existe para
mostrar lo que pasaria, no para negarse (ADR 0009).

-FromHead es el criterio de Publish-NodeApi (ADR 0031), que compila y empaqueta HEAD en un clon
del commit y no el working dir: sin repositorio git falla (no hay commit del cual compilar; con
-Lenient devuelve InGitRepo = $false para que el plan lo muestre como bloqueante), y los mensajes
dicen que los cambios sin commitear no van en el release.

Devuelve ReleaseId, Commit (sha corto de HEAD), GitSha (Commit, con -dirty si corresponde; es lo
que se registra en el RELEASE del servidor), InGitRepo y Dirty.

.PARAMETER ProjectRoot
Directorio del proyecto; en un monorepo el guard se acota a este subarbol (Test-CleanWorktree).

.PARAMETER Version
Version del proyecto (se descarta la build metadata).

.PARAMETER Artifact
Sujeto del mensaje de error ('El binario', 'El sitio'), para que diga que se arma.
#>
function Resolve-ReleaseIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter()][switch]$AllowDirty,
        [Parameter()][switch]$Lenient,
        [Parameter()][string]$Artifact = 'El artefacto',
        [Parameter()][switch]$FromHead
    )

    $baseVersion = ($Version -split '\+')[0]

    $sha = "$(& git -C $ProjectRoot rev-parse --short HEAD 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0 -or -not $sha) {
        if ($FromHead -and -not $Lenient) {
            throw "$Artifact se compila y se empaqueta desde HEAD (un clon del commit): hace falta un repositorio git con al menos un commit, y no se detectó uno en $ProjectRoot."
        }
        return [pscustomobject]@{
            ReleaseId = "v$baseVersion"
            Commit    = ''
            GitSha    = ''
            InGitRepo = $false
            Dirty     = $false
        }
    }

    $commit = $sha
    $dirty = -not (Test-CleanWorktree -Path $ProjectRoot)
    if ($dirty) {
        if (-not $AllowDirty -and -not $Lenient) {
            if ($FromHead) {
                throw "El árbol de trabajo tiene cambios sin commitear en $ProjectRoot. $Artifact se arma desde HEAD ($commit, en un clon del commit), así que esos cambios no irían en el release. Commitee los cambios, o use -AllowDirty para desplegar HEAD sin ellos (el release se marca -dirty)."
            }
            throw "El árbol de trabajo tiene cambios sin commitear. $Artifact se arma con lo que hay en disco y el release se identifica por el commit; commitee los cambios o use -AllowDirty."
        }
        if ($AllowDirty -and -not $Lenient) {
            if ($FromHead) {
                Write-Warning "Árbol sucio: -AllowDirty despliega HEAD ($commit); los cambios sin commitear no van en el release. El release se marcará -dirty."
            } else {
                Write-Warning "Árbol sucio: -AllowDirty arma el working dir. La release se marcará -dirty."
            }
        }
        $sha = "$sha-dirty"
    }

    return [pscustomobject]@{
        ReleaseId = (Get-ReleaseId -Version $baseVersion -ShortSha $sha)
        Commit    = $commit
        GitSha    = $sha
        InGitRepo = $true
        Dirty     = $dirty
    }
}

<#
.SYNOPSIS
Escribe en OutPack el pack de los objetos indicados, con git pack-objects --stdout, sin archivos
temporales y sin pasar los bytes por texto.

.DESCRIPTION
La lista de objetos va por la entrada estándar y el pack sale por la salida estándar, copiado
byte a byte con System.Diagnostics.Process: en PowerShell 5.1, redirigir la salida de un
programa a un archivo la pasa por texto. En .NET Framework, la entrada estándar de Process usa
la codificación de la consola, y con UTF-8 antepone un BOM que git toma como parte del primer
objeto: mientras corre, la codificación de entrada de la consola es UTF-8 sin BOM.

Si git falla, borra OutPack y lanza un error con el mensaje de git.
#>
function Write-GitPackToFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$Objects,
        [Parameter(Mandatory = $true)][string]$OutPack,
        [string]$Commit = 'HEAD'
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $psi.Arguments = 'pack-objects -q --stdout'
    $psi.WorkingDirectory = (Resolve-Path -LiteralPath $Path).ProviderPath
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $noBom = New-Object System.Text.UTF8Encoding $false
    $restore = $null
    if ($psi.PSObject.Properties['StandardInputEncoding']) {
        $psi.StandardInputEncoding = $noBom
    } else {
        try {
            if ([Console]::InputEncoding.GetPreamble().Length -gt 0) {
                $restore = [Console]::InputEncoding
                [Console]::InputEncoding = $noBom
            }
        } catch { $restore = $null }
    }

    $code = -1
    $stderr = ''
    $out = [System.IO.File]::Create($OutPack)
    $p = $null
    try {
        try { $p = [System.Diagnostics.Process]::Start($psi) }
        finally { if ($restore) { try { [Console]::InputEncoding = $restore } catch { } } }
        $copy = $p.StandardOutput.BaseStream.CopyToAsync($out)
        $err = $p.StandardError.ReadToEndAsync()
        $bytes = [System.Text.Encoding]::ASCII.GetBytes((($Objects -join "`n") + "`n"))
        try {
            $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $p.StandardInput.BaseStream.Flush()
        } catch { }
        try { $p.StandardInput.Close() } catch { }
        $copy.Wait()
        $p.WaitForExit()
        $code = $p.ExitCode
        $stderr = "$($err.Result)".Trim()
    } catch {
        $out.Dispose()
        Remove-Item -LiteralPath $OutPack -Force -ErrorAction SilentlyContinue
        throw
    } finally {
        $out.Dispose()
        if ($p) { $p.Dispose() }
    }
    if ($code -ne 0 -or (Get-Item -LiteralPath $OutPack).Length -eq 0) {
        Remove-Item -LiteralPath $OutPack -Force -ErrorAction SilentlyContinue
        throw "git pack-objects falló al empaquetar HEAD ($Commit) de ${Path} (código $code): $stderr"
    }
}

<#
.SYNOPSIS
Lo necesario para armar en Linux un clon superficial del commit HEAD, leyendo el repositorio
sin escribir en él (ADR 0031, issue #221).

.DESCRIPTION
Escribe dos archivos fuera del repositorio:

  - OutPack: un pack de git con el commit HEAD y su árbol entero (todo el repositorio en ese
    commit, no solo el componente), sin la historia, y los tags anotados que apuntan a HEAD.
  - OutRefs: las refs, una por línea, '<sha> <ref>': primero '<sha> HEAD'; después la rama de
    HEAD ('<sha> refs/heads/<rama>'; ninguna con HEAD separado) y los tags que apuntan a HEAD.

Build-NodeApiPackage.sh arma con ellos, con el git de Linux, un repositorio superficial en el
directorio temporal y hace el checkout ahí. Así el build tiene un .git de verdad: git status
--porcelain limpio, git archive HEAD y git rev-parse HEAD con el sha real.

Solo se leen objetos y refs (rev-parse, symbolic-ref, for-each-ref, rev-list, pack-objects): no
se escriben objetos, refs, config ni el índice del repositorio, no se hace checkout ni se corre
git status. Funciona igual desde un worktree (.git es un archivo) y con HEAD separado. El pack
lleva los blobs tal como están en el commit: los fines de línea los resuelve el checkout en
Linux, con core.autocrlf=false y el .gitattributes del repositorio.

En un monorepo el componente vive en un subdir (p. ej. code/api): ComponentDir es esa ruta
relativa a la raíz del repositorio ('.' si el componente es la raíz), y el build corre en esa
carpeta del clon, así que un pathspec relativo (git archive HEAD -- .) funciona como en la
carpeta del proyecto.

Devuelve Commit (sha completo de HEAD), ComponentDir, Branch (refs/heads/<rama>, o vacío con
HEAD separado), Abbrev (el largo de git rev-parse --short HEAD en el repositorio), Pack y Refs.
Abbrev va al core.abbrev del clon: con pocos objetos, git acortaría el sha a menos caracteres que
en el proyecto, y un build que registra el sha corto no daría el mismo que el release.

.PARAMETER Path
Directorio del componente (desde donde se corre Publish-NodeApi).

.PARAMETER OutPack
Ruta del pack de salida.

.PARAMETER OutRefs
Ruta del archivo de refs de salida.

.EXAMPLE
$src = Export-GitHeadPack -Path (Get-Location) -OutPack $srcPack -OutRefs $srcRefs
#>
function Export-GitHeadPack {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$OutPack,
        [Parameter(Mandatory = $true)][string]$OutRefs
    )

    $commit = "$(& git -C $Path rev-parse --verify -q 'HEAD^{commit}' 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0 -or -not $commit) {
        throw "No se pudo leer HEAD en ${Path}: el artefacto se arma desde un clon del commit HEAD, y hace falta un repositorio git con al menos un commit."
    }
    $prefix = "$(& git -C $Path rev-parse --show-prefix 2>$null)".Trim().TrimEnd('/')
    $abbrev = "$(& git -C $Path rev-parse --short HEAD 2>$null)".Trim().Length
    $branch = "$(& git -C $Path symbolic-ref -q HEAD 2>$null)".Trim()
    $tags = @(& git -C $Path for-each-ref --points-at $commit --format='%(objectname) %(refname)' refs/tags 2>$null |
        Where-Object { $_ })

    # Las refs, con LF y sin BOM: las lee bash.
    $refs = @("$commit HEAD")
    if ($branch) { $refs += "$commit $branch" }
    $refs += $tags
    [System.IO.File]::WriteAllText($OutRefs, (($refs -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding $false))

    # Los objetos del commit (sin recorrer sus padres) y de los tags que apuntan a él.
    $wants = @($commit) + @($tags | ForEach-Object { ($_ -split ' ', 2)[0] })
    $objects = @(& git -C $Path rev-list --objects --no-object-names --no-walk @wants)
    if ($LASTEXITCODE -ne 0 -or $objects.Count -eq 0) {
        throw "git rev-list falló al listar los objetos de HEAD ($commit) en $Path."
    }

    # pack-objects --stdout: el pack sale por la salida estándar y se copia byte a byte a OutPack.
    # Con un nombre de base, pack-objects escribe sus temporales (tmp_pack_*, tmp_idx_*) en
    # objects/pack del repositorio y después los mueve: falla si esa carpeta es de solo lectura o
    # si OutPack está en otro sistema de archivos, y deja basura en el .git si se corta. Además
    # deja .idx y .rev de solo lectura junto a OutPack. Con --stdout no hay archivos temporales.
    # Process y no '>': en PowerShell 5.1 la salida de un programa redirigida a un archivo pasa por
    # texto y el pack se corrompe.
    Write-GitPackToFile -Path $Path -Objects $objects -OutPack $OutPack -Commit $commit

    return [pscustomobject]@{
        Commit       = $commit
        ComponentDir = if ($prefix) { $prefix } else { '.' }
        Branch       = $branch
        Abbrev       = $abbrev
        Pack         = $OutPack
        Refs         = $OutRefs
    }
}

<#
.SYNOPSIS
Decide como instalar node_modules de produccion segun el SO host (ADR 0003).

.DESCRIPTION
Los binarios nativos (p. ej. oracledb thick) se compilan por plataforma; un `npm ci`
en Windows produce un binario que no carga en el servidor Linux. En un host Windows la
instalacion se enruta a WSL para obtener binarios Linux; en Linux se instala nativo.
Helper de decision puro (sin efectos), testeable de forma unitaria.

.PARAMETER IsWindowsHost
$true si el host es Windows.

.EXAMPLE
$plan = Get-ProdModulesPlan -IsWindowsHost $IsWindows   # 'wsl' | 'native'
#>
function Get-ProdModulesPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [bool]$IsWindowsHost
    )

    if ($IsWindowsHost) { return 'wsl' }
    return 'native'
}

<#
.SYNOPSIS
Genera el ecosystem de pm2 en formato JSON (config-as-data) desde la topologia declarativa
de publish.yaml (ADR 0005).

.DESCRIPTION
pm2 carga JSON de forma nativa, sin la trampa CommonJS/ESM de un ecosystem.config.js en un
proyecto "type":"module". El schema es la interseccion systemd n pm2: por proceso solo se
admiten name, script, cwd y env. Las claves pm2-only (instances/cluster, cron_restart, watch,
max_memory_restart) quedan fuera y se rechazan; para esos casos existe la valvula de escape
ecosystem.config.cjs.

Sin -Processes genera un unico app (single-process) desde -AppName/-Entrypoint. El env de cada
proceso se fusiona SOBRE -RuntimeEnv (env no-secreto, versionado en publish.yaml).

.PARAMETER RuntimeEnv
Mapa de env no-secreto (runtime.env). Acepta hashtable o PSCustomObject (deserializado de YAML).

.PARAMETER Processes
Array de procesos (runtime.processes). Cada uno acepta name, script, cwd, env.

.PARAMETER WorkingDir
Directorio de trabajo del release tal como lo ve el supervisor: el symlink 'current'
(p. ej. /opt/app/api/current). Con este parametro cada app recibe un cwd absoluto: el
WorkingDir si no declara cwd, WorkingDir/<cwd> si lo declara relativo, y su cwd tal cual si es
absoluto.

Sin cwd, pm2 resuelve script y cwd contra process.cwd() del CLI, que Node entrega ya resuelto
(getcwd): el app quedaria registrado con releases/<release> y un 'pm2 restart' o un 'pm2
resurrect' tras cambiar 'current' seguirian corriendo el release viejo (#110).

.PARAMETER Interpreter
'none' para un binario nativo (cada app recibe "interpreter": "none"). Vacio: sin la clave.

.EXAMPLE
New-Pm2EcosystemJson -AppName 'agenda' -Entrypoint 'server.js' -RuntimeEnv @{ NODE_ENV = 'production' } `
    -WorkingDir '/opt/app/agenda/current'
#>
function New-Pm2EcosystemJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$AppName,
        [Parameter(Mandatory = $true)][string]$Entrypoint,
        [object]$RuntimeEnv,
        [object]$Processes,
        [ValidateSet('always', 'on-failure', 'no')][string]$Restart = 'always',
        [int]$RestartDelaySec = 5,
        [string]$WorkingDir,

        # Interprete de cada app. Vacio (default) = pm2 decide por la extension del script (node
        # para .js). 'none' = el script es un binario nativo y pm2 lo ejecuta directo
        # (Publish-DartApi). Va para todas las apps: no es parte del schema por proceso.
        [string]$Interpreter
    )

    # Interseccion systemd n pm2 (ADR 0005): unicas claves portables por proceso.
    $allowedKeys = @('name', 'script', 'cwd', 'env')

    # Lee una clave de un hashtable o de un PSCustomObject (YAML deserializado).
    $getKey = {
        param($obj, $key)
        if ($null -eq $obj) { return $null }
        if ($obj -is [System.Collections.IDictionary]) { return $obj[$key] }
        $prop = $obj.PSObject.Properties[$key]
        if ($prop) { return $prop.Value }
        return $null
    }

    # Enumera las claves de un hashtable o PSCustomObject.
    $keysOf = {
        param($obj)
        if ($null -eq $obj) { return @() }
        if ($obj -is [System.Collections.IDictionary]) { return @($obj.Keys) }
        return @($obj.PSObject.Properties.Name)
    }

    # Fusiona dos mapas de env (base + override) preservando strings.
    $mergeEnv = {
        param($base, $override)
        $m = [ordered]@{}
        foreach ($src in @($base, $override)) {
            if ($null -eq $src) { continue }
            foreach ($k in (& $keysOf $src)) { $m[[string]$k] = [string](& $getKey $src $k) }
        }
        return $m
    }

    $procList = if ($Processes) { @($Processes) } else { @([ordered]@{ name = $AppName; script = $Entrypoint }) }

    $apps = [System.Collections.ArrayList]::new()
    foreach ($p in $procList) {
        $bad = @((& $keysOf $p) | Where-Object { $_ -notin $allowedKeys })
        if ($bad.Count -gt 0) {
            throw "Clave(s) fuera de la interseccion systemd n pm2 en processes: $($bad -join ', '). El schema portable solo admite: $($allowedKeys -join ', '). Para configuracion pm2-only (instances/cluster, cron_restart, watch, max_memory_restart) use un ecosystem.config.cjs (valvula de escape, ADR 0005)."
        }

        $script = & $getKey $p 'script'
        if (-not $script) { $script = $Entrypoint }
        $mergedEnv = & $mergeEnv $RuntimeEnv (& $getKey $p 'env')

        $app = [ordered]@{
            name          = [string](& $getKey $p 'name')
            script        = [string]$script
            autorestart   = ($Restart -ne 'no')
            restart_delay = ($RestartDelaySec * 1000)
        }
        $cwd = [string](& $getKey $p 'cwd')
        if ($WorkingDir) {
            # El cwd se fija por el symlink 'current' (#110). Un cwd relativo se resolveria en
            # pm2 contra el release fisico; aqui se ancla a WorkingDir. Uno absoluto se respeta
            # solo si queda dentro de WorkingDir: fuera, pm2 no seguiria a 'current' (#148).
            $base = $WorkingDir.TrimEnd('/')
            if (-not $cwd) {
                $cwd = $base
            } elseif (-not $cwd.StartsWith('/')) {
                $rel = ($cwd -replace '^(\./)+', '').TrimEnd('/')
                $cwd = if ($rel -and $rel -ne '.') { "$base/$rel" } else { $base }
            } else {
                $parts = [System.Collections.Generic.List[string]]::new()
                foreach ($seg in $cwd -split '/') {
                    if ($seg -eq '..') { if ($parts.Count) { $parts.RemoveAt($parts.Count - 1) } }
                    elseif ($seg -and $seg -ne '.') { $parts.Add($seg) }
                }
                $norm = '/' + ($parts -join '/')
                if ($norm -ne $base -and -not $norm.StartsWith("$base/")) {
                    throw ("runtime.processes: el proceso '$($app.name)' declara el cwd '$cwd', fuera de $base. " +
                        "pm2 no seguiria a 'current' en un restart o un rollback (#148): declare un cwd " +
                        "relativo, o uno absoluto dentro de $base.")
                }
            }
        }
        if ($cwd) { $app['cwd'] = $cwd }
        if ($Interpreter) { $app['interpreter'] = $Interpreter }
        if ($mergedEnv.Count -gt 0) { $app['env'] = $mergedEnv }
        [void]$apps.Add($app)
    }

    return ([ordered]@{ apps = @($apps) } | ConvertTo-Json -Depth 6)
}

<#
.SYNOPSIS
Imprime el banner de un cmdlet, con la versión del módulo que lo está ejecutando.

.DESCRIPTION
La versión no es decoración. PowerShell no recarga un módulo ya importado aunque haya una versión
mayor instalada, así que una sesión puede estar corriendo código viejo sin que nada lo indique:
el plan sale con el formato de una versión y el comportamiento de otra, y diagnosticarlo obliga a
inspeccionar `Get-Module`. Con la versión en el banner se ve de entrada.

El ancho del marco se calcula, en vez de estar escrito a mano, para que el texto no lo desalinee.

.PARAMETER Title
Nombre del cmdlet, tal como se invoca.

.PARAMETER Version
Version a mostrar. Por defecto la del modulo que ejecuta. Es parametro para poder probar la
geometria con versiones de distinta longitud (prerelease, por ejemplo) sin publicar ninguna.

.PARAMETER MinWidth
Ancho interior minimo. No es un ancho fijo: si el texto no cabe, el marco crece. Existe para que
los banners de uso normal se vean todos igual de anchos en vez de bailar segun el nombre.
#>
function Show-MacssBanner {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Title,

        [Parameter()]
        [string]$Version,

        [Parameter()]
        [int]$MinWidth = 50
    )

    if (-not $PSBoundParameters.ContainsKey('Version')) {
        $Version = if ($ExecutionContext.SessionState.Module) {
            "v$($ExecutionContext.SessionState.Module.Version)"
        } else {
            '(versión desconocida)'
        }
    }

    $text  = "$Title — macss-devops $Version"
    $inner = [Math]::Max($MinWidth, $text.Length + 4)
    $pad   = $inner - $text.Length
    $left  = [Math]::Floor($pad / 2)

    Write-Host ""
    Write-Host ("╔" + ("═" * $inner) + "╗") -ForegroundColor Cyan
    Write-Host ("║" + (' ' * $left) + $text + (' ' * ($pad - $left)) + "║") -ForegroundColor Cyan
    Write-Host ("╚" + ("═" * $inner) + "╝") -ForegroundColor Cyan
    Write-Host ""
}
