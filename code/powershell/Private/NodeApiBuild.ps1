# NodeApiBuild.ps1 — el artefacto de Publish-NodeApi se arma en Linux, desde el commit (ADR 0031).
#
# build:true y build:false siguen el mismo camino:
#
#   1. preparar el árbol   git archive de HEAD (el subárbol del componente) -> un .tar
#   2. instalar y compilar Build-NodeApiPackage.sh lo desempaqueta en un directorio temporal de
#                          Linux (mktemp -d; en Windows, dentro de WSL y no en /mnt/c) y corre ahí
#                          npm ci / npm run build / npm ci --omit=dev
#   3. empaquetar          el mismo script verifica el entrypoint y que los .node sean ELF, y
#                          escribe el .tar.gz
#
# La carpeta del proyecto solo se lee (git archive). Su node_modules, su dist y lo que haya
# generado el desarrollador no se tocan (issue #189).
#
# Los tres pasos son funciones separadas del script bash (prepare_tree, install_and_build,
# package_release), para que un gestor de paquetes distinto (pnpm, issue #191) cambie solo el
# paso 2 y, si necesita la raíz del workspace, el 1.

<#
.SYNOPSIS
Dónde se arma el artefacto: el entorno de build del equipo que corre Publish-NodeApi (ADR 0031).

.DESCRIPTION
Un solo dato para el plan, el resumen del apply y los mensajes:

  - Windows: WSL (la distro de Get-ValidWSLDistro), en un directorio temporal del sistema de
    archivos de Linux, no en /mnt/c.
  - Linux:   este equipo, en un directorio temporal (mktemp -d).
  - macOS:   no sirve: npm ci compilaría los módulos nativos para macOS y el servidor es Linux.
             Error lo dice, y el plan lo muestra como bloqueante.

Devuelve Strategy ('wsl' o 'native', como Get-ProdModulesPlan), Distro, Where (el nombre corto:
'WSL (Ubuntu)', 'este equipo (Linux)'), Location (la frase del plan) y Error ($null si se puede
armar; en Windows sin WSL, el motivo).

.PARAMETER HostOS
Windows, Linux o macOS. Por defecto, el sistema que corre el módulo.
#>
function Get-NodeApiBuildEnvironment {
    [CmdletBinding()]
    param(
        [Parameter()][ValidateSet('Windows', 'Linux', 'macOS')][string]$HostOS
    )

    if (-not $HostOS) {
        $HostOS = if ($env:OS -eq 'Windows_NT') { 'Windows' }
                  elseif ((Get-Variable -Name IsMacOS -ValueOnly -ErrorAction SilentlyContinue)) { 'macOS' }
                  else { 'Linux' }
    }

    switch ($HostOS) {
        'Windows' {
            $distro = ''
            $err = $null
            try { $distro = Get-ValidWSLDistro } catch { $err = "WSL no está disponible para armar el artefacto: $($_.Exception.Message)" }
            $d = if ($distro) { $distro } else { '?' }
            return [pscustomobject]@{
                Strategy = 'wsl'; Distro = $distro; Where = "WSL ($d)"
                Location = "WSL ($d), en un directorio temporal del sistema de archivos de Linux (mktemp -d), no en /mnt/c"
                Error    = $err
            }
        }
        'Linux' {
            return [pscustomobject]@{
                Strategy = 'native'; Distro = ''; Where = 'este equipo (Linux)'
                Location = 'un directorio temporal de Linux (mktemp -d)'; Error = $null
            }
        }
        'macOS' {
            return [pscustomobject]@{
                Strategy = 'native'; Distro = ''; Where = 'este equipo (macOS)'
                Location = 'un directorio temporal de este equipo (mktemp -d), en macOS'
                Error    = 'macOS no sirve para armar el artefacto: npm ci compilaría los módulos nativos para macOS, y el servidor corre Linux. Ejecute Publish-NodeApi desde Linux, o desde Windows con WSL.'
            }
        }
    }
}

<#
.SYNOPSIS
Aviso del plan cuando el proyecto tiene un .npmrc que no está versionado.

.DESCRIPTION
El build corre sobre git archive de HEAD: un .npmrc gitignoreado (o sin commitear) no llega al
directorio temporal, y npm ci no ve su registry ni su token. Devuelve el texto del aviso, o $null
si no hay .npmrc o si está versionado.
#>
function Get-NodeApiUntrackedNpmrc {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$BuildWhere
    )

    if (-not (Test-Path -LiteralPath (Join-Path $ProjectRoot '.npmrc'))) { return $null }
    & git -C $ProjectRoot ls-files --error-unmatch -- .npmrc *> $null
    if ($LASTEXITCODE -eq 0) { return $null }
    return ".npmrc del proyecto no está versionado: el build parte del commit y no lo ve (npm ci no usará su registry ni su token). " +
        "Ponga esa configuración en ~/.npmrc de $BuildWhere, o versione el .npmrc si no tiene secretos."
}

<#
.SYNOPSIS
Pasos del armado del artefacto, tal como los lista -Plan.

.DESCRIPTION
Lo que el plan anuncia tiene que ser lo que -Apply hace (ADR 0009): el commit, el lugar, los
comandos y los chequeos antes de subir.
#>
function Get-NodeApiBuildPlanSteps {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][bool]$Build,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Commit,
        [Parameter(Mandatory = $true)][string]$Location,
        [Parameter(Mandatory = $true)][string]$Entrypoint
    )

    $c = if ($Commit) { $Commit } else { 'HEAD (no hay repositorio git: bloqueante)' }
    $steps = @("Copiar el commit $c (git archive de HEAD) a $Location; la carpeta del proyecto no se toca")
    if ($Build) {
        $steps += "Compilar ahí: npm ci (con devDependencies) + npm run build, y npm ci --omit=dev (módulos nativos para Linux)"
        $steps += "Verificar que exista $Entrypoint y que los .node sean ELF; empaquetar $(Get-NodeApiBuildOutputDir -Entrypoint $Entrypoint)/ + node_modules(prod) + package.json en tar.gz"
    } else {
        $steps += "Sin build (runtime.build=false): npm ci --omit=dev ahí (módulos nativos para Linux)"
        $steps += "Verificar que los .node sean ELF; empaquetar el fuente del commit + node_modules(prod) en tar.gz"
    }
    return $steps
}

<#
.SYNOPSIS
Lo que build:true empaqueta como salida compilada: el primer segmento del entrypoint.

.DESCRIPTION
dist/main.js -> dist. Con un entrypoint en la raíz (main.js) se empaqueta ese archivo.
#>
function Get-NodeApiBuildOutputDir {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Entrypoint)
    return (($Entrypoint -replace '\\', '/') -replace '^\./', '').Split('/')[0]
}

<#
.SYNOPSIS
Arma el artefacto de Publish-NodeApi en Linux, desde HEAD, sin tocar la carpeta del proyecto.

.DESCRIPTION
Mode 'build' (runtime.build: true): npm ci + npm run build + npm ci --omit=dev; el tarball lleva
la carpeta del entrypoint (dist/), node_modules de producción, package.json y el ecosystem de
pm2 si está versionado (ecosystem.config.json, .cjs o .js).

Mode 'source' (runtime.build: false): npm ci --omit=dev; el tarball lleva el fuente del commit y
node_modules de producción.

En los dos, antes de escribir el tarball, el script comprueba que el entrypoint exista y que
cada .node sea ELF. Un .node cuya carpeta o nombre de archivo nombra otra plataforma
(prebuilds/win32-x64/node.napi.node, oracledb-6.10.0-darwin-x64.node) se ignora, pero cada
paquete con módulos nativos tiene que traer al menos un ELF. Si algo falla no queda tarball, y el
error repite las líneas ERROR del script.

En Windows corre en WSL; en Linux, con bash. La única escritura fuera del directorio temporal de
Linux es el tarball de salida.
#>
function Invoke-NodeApiLinuxBuild {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][ValidateSet('build', 'source')][string]$Mode,
        [Parameter(Mandatory = $true)][string]$Entrypoint,
        [Parameter(Mandatory = $true)][string]$OutTarball,
        [Parameter()][bool]$IsWindowsHost = ($env:OS -eq 'Windows_NT'),
        # Major de Node que tiene que tener el node que compila (el del servidor); 0 = no se verifica.
        [Parameter()][int]$ExpectedNodeMajor = 0
    )

    $strategy = Get-ProdModulesPlan -IsWindowsHost $IsWindowsHost
    $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $tmp = [System.IO.Path]::GetTempPath()
    $srcTar = Join-Path $tmp "psdevops_src_$id.tar"
    $scriptTmp = Join-Path $tmp "psdevops_build_$id.sh"

    # El script se materializa con LF y sin BOM, y se ejecuta como archivo: por stdin, PowerShell
    # agrega un CRLF final que bash toma como un comando '\r'.
    $script = (Get-BashScript -ScriptName 'Build-NodeApiPackage.sh' -Placeholders @{}) -replace "`r`n", "`n" -replace "`r", "`n"
    [System.IO.File]::WriteAllText($scriptTmp, $script, (New-Object System.Text.UTF8Encoding $false))
    Remove-Item -LiteralPath $OutTarball -ErrorAction SilentlyContinue

    try {
        # 1. Preparar el árbol: el commit, no la carpeta.
        Export-GitSubtreeTar -Path $ProjectRoot -OutTar $srcTar

        # 2 y 3. Instalar, compilar, verificar y empaquetar, en Linux.
        $expect = if ($ExpectedNodeMajor -gt 0) { [string]$ExpectedNodeMajor } else { '' }
        $show = {
            process {
                $line = "$_"
                $color = if ($line -match '^ERROR:') { 'Red' } else { 'DarkGray' }
                Write-Host "    $line" -ForegroundColor $color
                $line
            }
        }
        if ($strategy -eq 'wsl') {
            $distro = Get-ValidWSLDistro
            $where = "WSL ($distro)"
            $lines = @(& wsl.exe -d $distro -- bash (ConvertTo-WSLPath -winPath $scriptTmp -WSLDistro $distro) `
                    (ConvertTo-WSLPath -winPath $srcTar -WSLDistro $distro) $Entrypoint `
                    (ConvertTo-WSLPath -winPath $OutTarball -WSLDistro $distro) $Mode $expect 2>&1 | & $show)
        } else {
            $where = 'Linux'
            $lines = @(& bash $scriptTmp $srcTar $Entrypoint $OutTarball $Mode $expect 2>&1 | & $show)
        }
        $code = $LASTEXITCODE

        if ($code -ne 0) {
            Remove-Item -LiteralPath $OutTarball -ErrorAction SilentlyContinue
            $errors = @($lines | Where-Object { $_ -match '^ERROR:' } | ForEach-Object { $_ -replace '^ERROR:\s*', '' })
            $detail = if ($errors.Count) { "`n  " + ($errors -join "`n  ") } else { ' Revise la salida anterior.' }
            throw "El armado del artefacto en $where falló (código $code).$detail"
        }
        if (-not (Test-Path -LiteralPath $OutTarball)) {
            throw "El armado del artefacto en $where terminó sin producir el tarball ($OutTarball)."
        }
    } finally {
        Remove-Item -LiteralPath $srcTar, $scriptTmp -ErrorAction SilentlyContinue
    }
}

# ─── El major de Node del build y el del servidor (ADR 0031) ─────────────────────────────────
#
# npm ci compila los módulos nativos con el node del entorno de build. Un addon que no sea N-API
# queda atado al ABI de ese major: compilado con Node 22 no carga con Node 20, y el despliegue
# terminaría en verde con una app que no arranca. Por eso el plan y el apply comparan los majors y
# bloquean si difieren, y bloquean también si no pueden saber la versión del servidor.

<#
.SYNOPSIS
Script bash que imprime NODE:<node -v>, o NODE:none si no hay node.

.DESCRIPTION
-LoadNvm es para el servidor: busca node como lo hacen Install-NodeApi.sh y Manage-NodeProcess.sh
(nvm si existe, luego el PATH), que es el node con el que pm2 o systemd arrancan la app. A
diferencia de Manage-NodeProcess.sh no cae a /usr/bin/node: si node no aparece, lo dice.

Sin -LoadNvm es para el entorno de build: Build-NodeApiPackage.sh usa el node del PATH, sin nvm.
#>
function New-NodeVersionProbeScript {
    [CmdletBinding()]
    param([switch]$LoadNvm)

    $nvm = if ($LoadNvm) {
        @'
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh" 2>/dev/null || true

'@
    } else { '' }
    return $nvm + @'
if command -v node >/dev/null 2>&1; then echo "NODE:$(node -v 2>/dev/null)"; else echo "NODE:none"; fi
'@
}

<#
.SYNOPSIS
Lee la línea NODE: de un sondeo. Devuelve Version y Major, o $null si no hay una versión válida.
#>
function ConvertFrom-NodeVersionOutput {
    [CmdletBinding()]
    param([Parameter()][AllowEmptyCollection()][AllowNull()][object[]]$Lines)

    foreach ($line in @($Lines)) {
        if ("$line".Trim() -match '^NODE:v?((\d+)\.\d+\.\d+)\s*$') {
            return [pscustomobject]@{ Version = $Matches[1]; Major = [int]$Matches[2] }
        }
    }
    return $null
}

<#
.SYNOPSIS
Versión de node del entorno de build, leída como la usa Build-NodeApiPackage.sh.

.DESCRIPTION
Corre el sondeo igual que el build (en Windows, wsl.exe -d <distro> -- bash <archivo>; en Linux,
bash <archivo>), así que ve el mismo PATH. Devuelve lo de ConvertFrom-NodeVersionOutput, o $null.
#>
function Get-NodeApiBuildNodeVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][ValidateSet('wsl', 'native')][string]$Strategy,
        [Parameter()][string]$Distro
    )

    $probe = Join-Path ([System.IO.Path]::GetTempPath()) "psdevops_nodever_$([guid]::NewGuid().ToString('N').Substring(0, 8)).sh"
    [System.IO.File]::WriteAllText($probe, ((New-NodeVersionProbeScript) -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding $false))
    try {
        $out = if ($Strategy -eq 'wsl') {
            if (-not $Distro) { return $null }
            & wsl.exe -d $Distro -- bash (ConvertTo-WSLPath -winPath $probe -WSLDistro $Distro) 2>$null
        } else {
            & bash $probe 2>$null
        }
        return (ConvertFrom-NodeVersionOutput -Lines @($out | ForEach-Object { "$_" }))
    } catch {
        return $null
    } finally {
        Remove-Item -LiteralPath $probe -ErrorAction SilentlyContinue
    }
}

<#
.SYNOPSIS
runtime.allowNodeMajorMismatch de publish.yaml: true o false, por defecto false.

.DESCRIPTION
Es la única forma de desplegar con majors distintos, y tiene que ser explícita: un valor que no
sea un booleano de YAML falla, en vez de interpretarse.
#>
function Get-NodeApiAllowNodeMajorMismatch {
    [CmdletBinding()]
    param([Parameter()]$PublishConfig)

    $runtime = if ($PublishConfig) { $PublishConfig.runtime } else { $null }
    if (-not $runtime -or $null -eq $runtime.allowNodeMajorMismatch) { return $false }
    $v = $runtime.allowNodeMajorMismatch
    if ($v -is [bool]) { return $v }
    throw "runtime.allowNodeMajorMismatch en publish.yaml tiene que ser true o false (sin comillas); vale '$v'."
}

<#
.SYNOPSIS
Compara el major de Node del entorno de build con el del servidor.

.DESCRIPTION
Devuelve Level (ok | warn | error), Text (qué pasa y qué hacer), Versions (las dos versiones, para
la fila Node: del plan y del resumen), BuildMajor (el major del node que compila, 0 si no se
encontró: se registra en el RELEASE y se compara con el node con que corre la app) y
ExpectedMajor (el major que el build tiene que tener, para que Build-NodeApiPackage.sh lo
verifique con el node que compila; 0 si no se verifica).

  - Sin la versión del servidor o sin node en el build: error. No se supone una versión.
  - Majors distintos: error, salvo AllowMismatch (runtime.allowNodeMajorMismatch: true): warn.
#>
function Get-NodeApiNodeMajorCheck {
    [CmdletBinding()]
    param(
        [Parameter()]$BuildNode,
        [Parameter()]$ServerNode,
        [Parameter(Mandatory = $true)][string]$BuildWhere,
        [Parameter(Mandatory = $true)][string]$Server,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$User,
        [Parameter()][bool]$AllowMismatch = $false
    )

    $b = if ($BuildNode) { "v$($BuildNode.Version)" } else { 'desconocido' }
    $s = if ($ServerNode) { "v$($ServerNode.Version)" } else { 'desconocido' }
    $versions = "$b en $BuildWhere (build), $s en el servidor $Server"
    $who = if ($User) { " para el usuario $User" } else { '' }
    # El major con que npm ci compila: se registra en el RELEASE y se compara con el node que corre.
    $buildMajor = if ($BuildNode) { [int]$BuildNode.Major } else { 0 }

    if (-not $ServerNode) {
        return [pscustomobject]@{
            Level = 'error'; Versions = $versions; ExpectedMajor = 0; BuildMajor = $buildMajor
            Text = "No se pudo determinar la versión de Node.js en el servidor $Server$who (se busca como al " +
                   "arrancar la app: nvm si existe, luego el PATH). Instale Node.js en el servidor, o revise " +
                   "~/.nvm de ese usuario; el despliegue no supone una versión."
        }
    }
    if (-not $BuildNode) {
        return [pscustomobject]@{
            Level = 'error'; Versions = $versions; ExpectedMajor = 0; BuildMajor = $buildMajor
            Text = "No se encontró node en $BuildWhere, donde se arma el artefacto (npm ci compila ahí los " +
                   "módulos nativos). Instale Node $($ServerNode.Major) en $BuildWhere, el major del servidor."
        }
    }
    if ($BuildNode.Major -eq $ServerNode.Major) {
        return [pscustomobject]@{
            Level = 'ok'; Versions = $versions; ExpectedMajor = $ServerNode.Major; BuildMajor = $buildMajor
            Text = "mismo major (Node $($ServerNode.Major))"
        }
    }
    if ($AllowMismatch) {
        return [pscustomobject]@{
            Level = 'warn'; Versions = $versions; ExpectedMajor = 0; BuildMajor = $buildMajor
            Text = "Node $($BuildNode.Major) en $BuildWhere y Node $($ServerNode.Major) en el servidor: se acepta por " +
                   "runtime.allowNodeMajorMismatch: true. Un módulo nativo que no sea N-API puede no cargar en el servidor."
        }
    }
    return [pscustomobject]@{
        Level = 'error'; Versions = $versions; ExpectedMajor = $ServerNode.Major; BuildMajor = $buildMajor
        Text = "Node $($BuildNode.Major) en $BuildWhere, donde npm ci compila los módulos nativos, y Node " +
               "$($ServerNode.Major) en el servidor $Server`: un módulo nativo compilado para Node $($BuildNode.Major) " +
               "puede no cargar con Node $($ServerNode.Major). Instale Node $($ServerNode.Major) en $BuildWhere " +
               "(o Node $($BuildNode.Major) en el servidor $Server). Si la app no tiene módulos nativos, o solo " +
               "usa N-API, declare runtime.allowNodeMajorMismatch: true en publish.yaml."
    }
}
