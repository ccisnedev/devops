# NodeApiBuild.ps1 — el artefacto de Publish-NodeApi se arma en Linux, desde el commit (ADR 0031).
#
# build:true y build:false siguen el mismo camino:
#
#   1. preparar el árbol   Export-GitHeadPack lee del repositorio el commit HEAD (un pack, sin la
#                          historia, y sus refs); Build-NodeApiPackage.sh arma con eso un clon
#                          superficial del repositorio entero en un directorio temporal de Linux
#                          (mktemp -d; en Windows, dentro de WSL y no en /mnt/c), con su .git
#                          (issue #221)
#   2. instalar y compilar en la carpeta del componente dentro del clon:
#                          npm ci / npm run build / npm ci --omit=dev, o
#                          pnpm install --frozen-lockfile / pnpm run build / pnpm deploy --prod
#   3. empaquetar          el mismo script verifica el entrypoint y escribe el .tar.gz
#
# La carpeta del proyecto solo se lee (objetos y refs de git). Su node_modules, su dist y lo que
# haya generado el desarrollador no se tocan (issue #189), y en su .git no se escribe nada.
#
# Los tres pasos son funciones separadas del script bash (prepare_tree, install_and_build,
# package_release). El gestor de paquetes (npm o pnpm, issue #191, ADR 0034) lo decide el campo
# packageManager (Resolve-NodeApiPackageManager) y cambia dos cosas: qué cubre el guard de árbol
# limpio (el componente con npm, el repositorio entero con pnpm) y los comandos del paso 2.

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
El build corre en un clon de HEAD: un .npmrc gitignoreado (o sin commitear) no llega al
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
El gestor de paquetes del componente: el campo packageManager del package.json más cercano que
lo tenga, desde la carpeta del componente hasta la raíz del repositorio (issue #191, ADR 0034).

.DESCRIPTION
Es la búsqueda que hace Corepack. El módulo no la amplía ni la interpreta:

  - sin el campo, o npm@...   npm, como antes (la versión declarada no se instala)
  - pnpm@X.Y.Z, X >= 10       pnpm, en esa versión exacta
  - cualquier otro valor      Error: yarn, bun, pnpm 9, un rango, un tag, un sufijo +sha...

Devuelve:
  Name, Version, Spec  'npm' / '' / 'npm', o 'pnpm' / '10.34.10' / 'pnpm@10.34.10'; Name es $null
                       si hay Error
  Value                el valor del campo tal como está ($null sin el campo)
  DeclaredIn           el package.json que lo declara, relativo a la raíz del repositorio
  ArchiveRoot          la carpeta de la que se lee HEAD para el clon y que cubre el guard de árbol
                       limpio: el componente con npm; la raíz del repositorio con pnpm, porque el
                       lockfile, pnpm-workspace.yaml y los parches pueden estar por encima
  Component            la carpeta del componente dentro de lo archivado ('.' con npm)
  Error                $null, o qué archivo declara qué y un ejemplo válido

.PARAMETER ProjectRoot
La carpeta del componente (desde donde se corre Publish-NodeApi).
#>
function Resolve-NodeApiPackageManager {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ProjectRoot)

    $component = [IO.Path]::GetFullPath($ProjectRoot).TrimEnd('\', '/')
    $top = "$(& git -C $component rev-parse --show-toplevel 2>$null)".Trim()
    $repoRoot = if ($LASTEXITCODE -eq 0 -and $top) { [IO.Path]::GetFullPath($top).TrimEnd('\', '/') } else { $component }
    $prefix = "$(& git -C $component rev-parse --show-prefix 2>$null)".Trim().TrimEnd('/')

    # Las carpetas candidatas salen del prefijo que da git (apps/api -> apps/api, apps, la raíz),
    # no de comparar rutas: así la búsqueda nunca sale del repositorio.
    $segments = @(if ($prefix) { $prefix.Split('/') })
    $declaredIn = $null
    $value = $null
    for ($i = $segments.Count; $i -ge 0; $i--) {
        $rel = if ($i -gt 0) { $segments[0..($i - 1)] -join '/' } else { '' }
        $file = if ($rel) { Join-Path (Join-Path $repoRoot $rel) 'package.json' } else { Join-Path $repoRoot 'package.json' }
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
        $json = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
        if ($json.PSObject.Properties.Name -contains 'packageManager') {
            $declaredIn = if ($rel) { "$rel/package.json" } else { 'package.json' }
            $value = $json.packageManager
            break
        }
    }

    $r = [pscustomobject]@{
        Name = 'npm'; Version = ''; Spec = 'npm'; Value = $value; DeclaredIn = $declaredIn
        ArchiveRoot = $component; Component = '.'; Error = $null
    }
    if ($null -eq $declaredIn) { return $r }
    if ($value -is [string] -and $value -match '^npm@') { return $r }
    if ($value -is [string] -and $value -match '^pnpm@((\d+)\.\d+\.\d+)$' -and [int]$Matches[2] -ge 10) {
        $r.Name = 'pnpm'; $r.Version = $Matches[1]; $r.Spec = "pnpm@$($Matches[1])"
        $r.ArchiveRoot = $repoRoot
        $r.Component = if ($prefix) { $prefix } else { '.' }
        return $r
    }

    $shown = ConvertTo-Json -InputObject $value -Compress
    $r.Name = $null; $r.Spec = $null
    $r.Error = "$declaredIn declara `"packageManager`": $shown. Publish-NodeApi despliega con npm (sin el campo, o " +
        "npm@...) o con pnpm 10 o posterior en una versión exacta X.Y.Z, sin rango, tag ni sufijo +sha; por ejemplo " +
        "`"packageManager`": `"pnpm@10.34.10`". Yarn, bun y pnpm 9 no se despliegan."
    return $r
}

<#
.SYNOPSIS
La fila Origen del plan y del resumen de -Apply: el commit, el árbol, el gestor de paquetes y
dónde se arma.
#>
function Get-NodeApiOriginText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Commit,
        [Parameter(Mandatory = $true)][string]$Location,
        [Parameter(Mandatory = $true)]$PackageManager
    )

    $pm = $PackageManager
    if ($pm.Name -eq 'pnpm') {
        $tree = if ($pm.Component -eq '.') { 'el repositorio entero' } else { "el repositorio entero con el componente en $($pm.Component)" }
        return "commit $Commit (HEAD), $tree, se arma en $Location; pnpm $($pm.Version) (packageManager de $($pm.DeclaredIn))"
    }
    $how = if ($pm.DeclaredIn) { "npm (packageManager `"$($pm.Value)`" de $($pm.DeclaredIn); se usa el npm del entorno de build)" } else { 'npm (sin packageManager)' }
    return "commit $Commit (HEAD), se arma en $Location; $how"
}

<#
.SYNOPSIS
Pasos del armado del artefacto, tal como los lista -Plan.

.DESCRIPTION
Lo que el plan anuncia tiene que ser lo que -Apply hace (ADR 0009): el commit, el lugar, los
comandos y los chequeos antes de subir. Con pnpm, los comandos exactos de
Build-NodeApiPackage.sh (ADR 0034).
#>
function Get-NodeApiBuildPlanSteps {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][bool]$Build,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Commit,
        [Parameter(Mandatory = $true)][string]$Location,
        [Parameter(Mandatory = $true)][string]$Entrypoint,
        [Parameter(Mandatory = $true)]$PackageManager
    )

    $c = if ($Commit) { $Commit } else { 'HEAD (no hay repositorio git: bloqueante)' }
    $copy = "Copiar el commit $c como un clon superficial de git del repositorio entero (solo ese commit, con su .git: el build puede usar git status, git archive o git rev-parse) a $Location; la carpeta del proyecto no se toca, solo se lee"
    if ($PackageManager.Name -eq 'pnpm') {
        $where = if ($PackageManager.Component -eq '.') { 'En la raíz' } else { "En $($PackageManager.Component)" }
        $deploy = 'pnpm --filter . deploy --prod --config.force-legacy-deploy=false <tmp>/prod'
        $steps = @(
            $copy
            "Instalar pnpm $($PackageManager.Version) ahí: npm install --prefix <tmp>/pm $($PackageManager.Spec) (se borra con el temporal)"
        )
        if ($Build) {
            $steps += "$where`: pnpm install --frozen-lockfile + pnpm run build, y $deploy (módulos nativos para Linux)"
            $steps += "Verificar que exista $Entrypoint; empaquetar $(Get-NodeApiBuildOutputDir -Entrypoint $Entrypoint)/ + package.json (del componente) + node_modules (de <tmp>/prod) en tar.gz"
        } else {
            $steps += "$where (runtime.build=false): pnpm install --frozen-lockfile, y $deploy (módulos nativos para Linux)"
            $steps += "Empaquetar el fuente del componente (sin su .git) + node_modules (de <tmp>/prod) en tar.gz"
        }
        return $steps
    }

    $steps = @($copy)
    if ($Build) {
        $steps += "Compilar ahí, en la carpeta del componente: npm ci (con devDependencies) + npm run build, y npm ci --omit=dev (módulos nativos para Linux)"
        $steps += "Verificar que exista $Entrypoint; empaquetar $(Get-NodeApiBuildOutputDir -Entrypoint $Entrypoint)/ + node_modules(prod) + package.json en tar.gz"
    } else {
        $steps += "Sin build (runtime.build=false): npm ci --omit=dev ahí (módulos nativos para Linux)"
        $steps += "Empaquetar el fuente del commit (sin su .git) + node_modules(prod) en tar.gz"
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
Mode 'build' (runtime.build: true): con npm, npm ci + npm run build + npm ci --omit=dev; con
pnpm, pnpm install --frozen-lockfile + pnpm run build + pnpm deploy --prod. El tarball lleva la
carpeta del entrypoint (dist/), node_modules de producción, package.json y el ecosystem de pm2 si
está versionado (ecosystem.config.json, .cjs o .js).

Mode 'source' (runtime.build: false): npm ci --omit=dev, o pnpm install --frozen-lockfile +
pnpm deploy --prod; el tarball lleva el fuente del componente y node_modules de producción.

En qué carpeta del clon corren los comandos lo dice -PackageManager (lo que devuelve
Resolve-NodeApiPackageManager): HEAD se lee de ArchiveRoot, y el build corre en la carpeta del
componente, relativa a la raíz del repositorio.

En los dos, antes de escribir el tarball, el script comprueba que el entrypoint exista. Si algo
falla no queda tarball, y el error repite las líneas ERROR del script; la salida de npm o pnpm se
muestra tal cual.

El build corre en un clon superficial de HEAD (Export-GitHeadPack + prepare_tree del script), en
la carpeta del componente dentro del clon: git funciona en el build como en la carpeta del
proyecto (issue #221). Del proyecto solo se leen objetos y refs de git.

En Windows corre en WSL; en Linux, con bash. Fuera del directorio temporal de Linux solo se
escriben el tarball de salida y, en el temporal del equipo, el pack y las refs de HEAD y el
script, que se borran al terminar.
#>
function Invoke-NodeApiLinuxBuild {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]$PackageManager,
        [Parameter(Mandatory = $true)][ValidateSet('build', 'source')][string]$Mode,
        [Parameter(Mandatory = $true)][string]$Entrypoint,
        [Parameter(Mandatory = $true)][string]$OutTarball,
        [Parameter()][bool]$IsWindowsHost = ($env:OS -eq 'Windows_NT')
    )

    $strategy = Get-ProdModulesPlan -IsWindowsHost $IsWindowsHost
    $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $tmp = [System.IO.Path]::GetTempPath()
    $srcPack = Join-Path $tmp "psdevops_src_$id.pack"
    $srcRefs = Join-Path $tmp "psdevops_src_$id.refs"
    $scriptTmp = Join-Path $tmp "psdevops_build_$id.sh"

    # El script se materializa con LF y sin BOM, y se ejecuta como archivo: por stdin, PowerShell
    # agrega un CRLF final que bash toma como un comando '\r'.
    $script = (Get-BashScript -ScriptName 'Build-NodeApiPackage.sh' -Placeholders @{}) -replace "`r`n", "`n" -replace "`r", "`n"
    [System.IO.File]::WriteAllText($scriptTmp, $script, (New-Object System.Text.UTF8Encoding $false))
    Remove-Item -LiteralPath $OutTarball -ErrorAction SilentlyContinue

    try {
        # 1. Preparar el árbol: el commit, no la carpeta. El clon se arma en Linux (prepare_tree).
        $src = Export-GitHeadPack -Path $PackageManager.ArchiveRoot -OutPack $srcPack -OutRefs $srcRefs
        # La carpeta del componente, relativa a la raíz del repositorio: ArchiveRoot (el componente
        # con npm, la raíz con pnpm) más Component (relativo a ArchiveRoot).
        $component = (@($src.ComponentDir, $PackageManager.Component) -ne '.') -join '/'
        if (-not $component) { $component = '.' }
        $pmArgs = @($PackageManager.Spec, $component, $src.Abbrev)

        # 2 y 3. Instalar, compilar, verificar y empaquetar, en Linux.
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
            # -e: wsl.exe ejecuta bash con estos argumentos tal cual. Con --, los pasa por el shell de
            # Linux, que expande $ y se rompe con una comilla en la ruta del componente.
            $lines = @(& wsl.exe -d $distro -e bash (ConvertTo-WSLPath -winPath $scriptTmp -WSLDistro $distro) `
                    (ConvertTo-WSLPath -winPath $srcPack -WSLDistro $distro) `
                    (ConvertTo-WSLPath -winPath $srcRefs -WSLDistro $distro) $Entrypoint `
                    (ConvertTo-WSLPath -winPath $OutTarball -WSLDistro $distro) $Mode @pmArgs 2>&1 | & $show)
        } else {
            $where = 'Linux'
            $lines = @(& bash $scriptTmp $srcPack $srcRefs $Entrypoint $OutTarball $Mode @pmArgs 2>&1 | & $show)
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
        # -Force: un archivo de solo lectura no se borra sin él, y SilentlyContinue lo callaría.
        Remove-Item -LiteralPath $srcPack, $srcRefs, $scriptTmp -Force -ErrorAction SilentlyContinue
    }
}

# ─── El major de Node del build y el del servidor (ADR 0031) ─────────────────────────────────
#
# npm ci compila los módulos nativos con el node del entorno de build. Un addon que no sea N-API
# queda atado al ABI de ese major: compilado con Node 22 no carga con Node 20, y el despliegue
# terminaría en verde con una app que no arranca. Por eso el plan y el apply comparan los majors y
# bloquean si difieren, o si no pueden leer alguno de los dos. No hay opt-out.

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
Corre el sondeo igual que el build (en Windows, wsl.exe -d <distro> -e bash <archivo>; en Linux,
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
            & wsl.exe -d $Distro -e bash (ConvertTo-WSLPath -winPath $probe -WSLDistro $Distro) 2>$null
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
Compara el major de Node del entorno de build con el del servidor.

.DESCRIPTION
Devuelve Level (ok | error), Text (qué pasa y qué hacer) y Versions (las dos versiones, para la
fila Node: del plan y del resumen). Sin la versión de uno de los dos lados, o con majors
distintos: error. No se supone una versión, y no hay opt-out.
#>
function Get-NodeApiNodeMajorCheck {
    [CmdletBinding()]
    param(
        [Parameter()]$BuildNode,
        [Parameter()]$ServerNode,
        [Parameter(Mandatory = $true)][string]$BuildWhere,
        [Parameter(Mandatory = $true)][string]$Server,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$User
    )

    $b = if ($BuildNode) { "v$($BuildNode.Version)" } else { 'desconocido' }
    $s = if ($ServerNode) { "v$($ServerNode.Version)" } else { 'desconocido' }
    $versions = "$b en $BuildWhere (build), $s en el servidor $Server"
    $who = if ($User) { " para el usuario $User" } else { '' }

    if (-not $ServerNode) {
        return [pscustomobject]@{
            Level = 'error'; Versions = $versions
            Text = "No se pudo determinar la versión de Node.js en el servidor $Server$who (se busca como al " +
                   "arrancar la app: nvm si existe, luego el PATH). Instale Node.js en el servidor, o revise " +
                   "~/.nvm de ese usuario; el despliegue no supone una versión."
        }
    }
    if (-not $BuildNode) {
        return [pscustomobject]@{
            Level = 'error'; Versions = $versions
            Text = "No se encontró node en $BuildWhere, donde se arma el artefacto (npm ci compila ahí los " +
                   "módulos nativos). Instale Node $($ServerNode.Major) en $BuildWhere, el major del servidor."
        }
    }
    if ($BuildNode.Major -eq $ServerNode.Major) {
        return [pscustomobject]@{
            Level = 'ok'; Versions = $versions
            Text = "mismo major (Node $($ServerNode.Major))"
        }
    }
    return [pscustomobject]@{
        Level = 'error'; Versions = $versions
        Text = "Node $($BuildNode.Major) en $BuildWhere, donde npm ci compila los módulos nativos, y Node " +
               "$($ServerNode.Major) en el servidor $Server`: un módulo nativo compilado para Node $($BuildNode.Major) " +
               "puede no cargar con Node $($ServerNode.Major). Instale Node $($ServerNode.Major) en $BuildWhere " +
               "(o Node $($BuildNode.Major) en el servidor $Server)."
    }
}
