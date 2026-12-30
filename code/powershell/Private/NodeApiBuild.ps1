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
Commit desde el que se arma el release, con la regla del árbol limpio (ADR 0003, ADR 0031).

.DESCRIPTION
Publish-NodeApi compila y empaqueta HEAD (git archive), con build:true y con build:false. Un árbol
con cambios sin commitear desplegaría algo distinto de lo que se ve, así que:

  - Árbol limpio:                v1.2.3+abc1234
  - Árbol sucio:                 falla, salvo -AllowDirty: despliega HEAD (sin esos cambios) y el
                                 release es v1.2.3+abc1234-dirty
  - Sin repositorio git:         falla: no hay commit del cual compilar

El guard se acota al subárbol de ProjectRoot (Test-CleanWorktree): en un monorepo, cambios en
otro componente no bloquean. Los archivos ignorados por git (node_modules, dist) no cuentan.

-Lenient (para -Plan) no falla: con el árbol sucio marca -dirty y sigue, y sin repositorio git
devuelve InGitRepo = $false y ReleaseId v{version}, para que el plan lo muestre como bloqueante.
Un plan existe para mostrar lo que pasaría, no para negarse (ADR 0009).

Devuelve ReleaseId, Commit (sha corto de HEAD), GitSha (Commit, con -dirty si corresponde; es lo
que se registra en el RELEASE del servidor), Dirty e InGitRepo.
#>
function Resolve-NodeApiSourceCommit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ProjectRoot,
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter()][switch]$AllowDirty,
        [Parameter()][switch]$Lenient
    )

    $sha = "$(& git -C $ProjectRoot rev-parse --short HEAD 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0 -or -not $sha) {
        if ($Lenient) {
            return [pscustomobject]@{
                ReleaseId = "v$(($Version -split '\+')[0])"
                Commit    = ''
                GitSha    = ''
                Dirty     = $false
                InGitRepo = $false
            }
        }
        throw "Publish-NodeApi requiere un repositorio git con al menos un commit: el artefacto se compila y se empaqueta desde HEAD (git archive). No se detectó uno en $ProjectRoot."
    }

    $dirty = -not (Test-CleanWorktree -Path $ProjectRoot)
    $gitSha = $sha
    if ($dirty) {
        if (-not $AllowDirty -and -not $Lenient) {
            throw "El árbol de trabajo tiene cambios sin commitear en $ProjectRoot. Publish-NodeApi compila y empaqueta desde HEAD ($sha, git archive), así que esos cambios no irían en el release. Commitee los cambios, o use -AllowDirty para desplegar HEAD sin ellos (el release se marca -dirty)."
        }
        if ($AllowDirty -and -not $Lenient) {
            Write-Warning "Árbol sucio: -AllowDirty despliega HEAD ($sha); los cambios sin commitear no van en el release. El release se marcará -dirty."
        }
        $gitSha = "$sha-dirty"
    }

    return [pscustomobject]@{
        ReleaseId = (Get-ReleaseId -Version $Version -ShortSha $gitSha)
        Commit    = $sha
        GitSha    = $gitSha
        Dirty     = $dirty
        InGitRepo = $true
    }
}

<#
.SYNOPSIS
Dónde se compila, en palabras, para el plan y el resumen del despliegue.

.PARAMETER Strategy
'wsl' (host Windows) o 'native' (host Linux), como lo decide Get-ProdModulesPlan.
#>
function Get-NodeApiBuildLocation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][ValidateSet('wsl', 'native')][string]$Strategy,
        [Parameter()][string]$Distro
    )

    if ($Strategy -eq 'wsl') {
        $d = if ($Distro) { $Distro } else { '?' }
        return "WSL ($d), en un directorio temporal del sistema de archivos de Linux (mktemp -d), no en /mnt/c"
    }
    return "un directorio temporal de Linux (mktemp -d)"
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
la carpeta del entrypoint (dist/), node_modules de producción, package.json y
ecosystem.config.js si está versionado.

Mode 'source' (runtime.build: false): npm ci --omit=dev; el tarball lleva el fuente del commit y
node_modules de producción.

En los dos, antes de escribir el tarball, el script comprueba que el entrypoint exista y que
cada .node sea ELF (los de una carpeta de otra plataforma, como prebuilds/win32-x64, se
ignoran). Si algo falla no queda tarball, y el error repite las líneas ERROR del script.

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
        [Parameter()][bool]$IsWindowsHost = ($env:OS -eq 'Windows_NT')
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
                    (ConvertTo-WSLPath -winPath $OutTarball -WSLDistro $distro) $Mode 2>&1 | & $show)
        } else {
            $where = 'Linux'
            $lines = @(& bash $scriptTmp $srcTar $Entrypoint $OutTarball $Mode 2>&1 | & $show)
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
