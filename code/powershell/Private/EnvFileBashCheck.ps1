# EnvFileBashCheck.ps1
# El env file que bash va a cargar, revisado antes de subirlo (issue #151).
#
# Sin ecosystem (Publish-DartApi, o Publish-NodeApi sin runtime.env/runtime.processes),
# Manage-NodeProcess.sh carga el .env con 'set -a; . .env' para que pm2 arranque la app con esas
# variables. dotenv y package:dotenv aceptan 'CLAVE=valor con espacios'; bash no: lo lee como
# 'CLAVE=valor' seguido del comando 'con'. Con 'set -e' el script terminaba con la app ya borrada
# de pm2. 'bash -n' no lo detecta, porque la línea es sintácticamente un comando.
#
# Esta revisión lee el archivo como lo leería bash, sin ejecutar nada, y separa dos casos:
#
#   error  bash no lo carga como la asignación que se escribió: falla, ejecuta algo (un comando,
#          una sustitución, un operador) o parte la línea. -Plan lo muestra como bloqueante y
#          -Apply / -PushShared se niegan antes de subir nada.
#   warn   bash lo carga, pero con otro valor ('$' que se expande, comillas o barras invertidas
#          que se quitan). Puede ser a propósito, así que avisa y no bloquea.
#
# Solo se informan la línea y la clave. El valor nunca: es un secreto, y la salida del plan y
# del apply termina en logs de CI.

$script:EnvBashReason = @{
    Space        = "espacio sin comillas en el valor: bash toma la primera palabra y ejecuta el resto como un comando"
    SpaceAtEqual = "espacio alrededor del '=': bash ejecuta la línea como un comando"
    KeyName      = "nombre de clave inválido para bash (letras, dígitos y '_', sin empezar por un dígito)"
    NotAssign    = "no es una asignación CLAVE=valor: bash la ejecuta como un comando"
    SingleQuote  = "comilla simple sin cerrar: bash no puede cargar el archivo"
    DoubleQuote  = "comilla doble sin cerrar: bash no puede cargar el archivo"
    CmdSubst     = "sustitución de comandos (`$(...) o comillas invertidas) fuera de comillas simples: bash la ejecuta al cargar el archivo"
    Operator     = "carácter de shell sin comillas (; & | < > ( )): bash lo interpreta como un operador y parte la línea"
    Continuation = "termina en '\': bash une la línea siguiente al valor"
    Expansion    = "'`$' fuera de comillas simples: bash lo expande y la app recibe otro valor"
    MixedQuotes  = "comillas dentro del valor: bash las quita y la app recibe otro valor"
    Backslash    = "barra invertida sin comillas: bash la quita y la app recibe otro valor"
}

$script:EnvBashFix = "Ponga el valor entre comillas simples: CLAVE='valor con espacios'. La app lo recibe sin las comillas " +
                     "(dotenv y package:dotenv las quitan, como bash). Si el valor lleva una comilla simple, use comillas dobles."

function Get-EnvFileBashProblem {
    <#
    .SYNOPSIS
    Las líneas de un env file que bash no cargaría como asignación literal. Nunca los valores.
    .DESCRIPTION
    Recorre el texto como lo haría bash al cargarlo con 'set -a; . archivo', sin ejecutarlo. Un
    valor entre comillas puede ocupar varias líneas (una llave PEM): bash y dotenv lo aceptan.
    Devuelve un objeto por sentencia con problema: Line (donde empieza), Key ($null si no hay
    una clave que se pueda mostrar), Level (error | warn) y Reason. Ninguno lleva el valor.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines
    )

    $texto = (@($Lines) | ForEach-Object { "$_" -replace "`r$", '' }) -join "`n"
    $n = $texto.Length
    $i = 0
    $linea = 1
    $hallazgos = [System.Collections.Generic.List[object]]::new()

    # Caracteres que, tras un '$', hacen que bash expanda algo. Sin comillas también $'...' y
    # $"..."; entre comillas dobles esas dos formas son literales.
    $expande = '[A-Za-z0-9_{@*#?$!''"-]'
    $expandeEnDobles = '[A-Za-z0-9_{@*#?$!-]'

    function Skip-ToLineEnd([int]$Desde) {
        $k = $texto.IndexOf("`n", $Desde)
        if ($k -lt 0) { return $n }
        return $k
    }
    function Get-NewLines([int]$Desde, [int]$Hasta) {
        $c = 0
        for ($k = $Desde; $k -lt $Hasta; $k++) { if ($texto[$k] -eq "`n") { $c++ } }
        return $c
    }
    function Add-Problem([int]$Line, $Key, [string]$Level, [string]$Reason) {
        $hallazgos.Add([pscustomobject]@{ Line = $Line; Key = $Key; Level = $Level; Reason = $Reason })
    }

    while ($i -lt $n) {
        # Comienzo de una línea: sangría, línea vacía o comentario.
        while ($i -lt $n -and ($texto[$i] -eq ' ' -or $texto[$i] -eq "`t")) { $i++ }
        if ($i -ge $n) { break }
        if ($texto[$i] -eq "`n") { $i++; $linea++; continue }
        if ($texto[$i] -eq '#') { $i = Skip-ToLineEnd $i; continue }

        $inicio = $linea
        $fisica = $texto.Substring($i, (Skip-ToLineEnd $i) - $i)
        if ($fisica -match '^export[ \t]+') {
            $i += $Matches[0].Length
            $fisica = $fisica.Substring($Matches[0].Length)
        }

        if ($fisica -notmatch '^([A-Za-z_][A-Za-z0-9_]*)=') {
            # No es una asignación para bash. La clave se muestra solo si lo que hay antes del '='
            # tiene forma de nombre: una línea sin '=' puede ser un secreto pegado sin clave.
            if ($fisica -match '^([A-Za-z_][A-Za-z0-9_]*)[ \t]+=') {
                Add-Problem $inicio $Matches[1] 'error' $script:EnvBashReason.SpaceAtEqual
            } elseif ($fisica -match '^([A-Za-z0-9_.\-]+)[ \t]*=') {
                Add-Problem $inicio $Matches[1] 'error' $script:EnvBashReason.KeyName
            } else {
                Add-Problem $inicio $null 'error' $script:EnvBashReason.NotAssign
            }
            $i = Skip-ToLineEnd $i
            continue
        }

        $clave = $Matches[1]
        $i += $Matches[0].Length
        $palabra = $i      # donde empieza el valor
        $error_ = $null
        $aviso = $null

        while ($i -lt $n) {
            $c = $texto[$i]

            if ($c -eq "`n") { break }

            if ($c -eq ' ' -or $c -eq "`t") {
                # Fin de la palabra: lo que sigue en la línea solo puede ser un comentario.
                $j = $i
                while ($j -lt $n -and ($texto[$j] -eq ' ' -or $texto[$j] -eq "`t")) { $j++ }
                if ($j -lt $n -and $texto[$j] -ne "`n" -and $texto[$j] -ne '#') {
                    if (-not $error_) { $error_ = $script:EnvBashReason.Space }
                }
                $i = Skip-ToLineEnd $i
                break
            }

            if ($c -eq "'") {
                if ($i -ne $palabra) { $aviso = $script:EnvBashReason.MixedQuotes }
                $cierre = $texto.IndexOf("'", $i + 1)
                if ($cierre -lt 0) {
                    if (-not $error_) { $error_ = $script:EnvBashReason.SingleQuote }
                    $linea += Get-NewLines $i $n
                    $i = $n
                    break
                }
                $linea += Get-NewLines $i $cierre
                $i = $cierre + 1
                if ($i -lt $n -and $texto[$i] -notmatch '[ \t\n]') { $aviso = $script:EnvBashReason.MixedQuotes }
                continue
            }

            if ($c -eq '"') {
                if ($i -ne $palabra) { $aviso = $script:EnvBashReason.MixedQuotes }
                $j = $i + 1
                $cerrada = $false
                while ($j -lt $n) {
                    $d = $texto[$j]
                    if ($d -eq '\') {
                        if ($j + 1 -lt $n -and $texto[$j + 1] -eq "`n") { $linea++ }
                        $j += 2
                        continue
                    }
                    if ($d -eq '"') { $cerrada = $true; break }
                    if ($d -eq '`') { if (-not $error_) { $error_ = $script:EnvBashReason.CmdSubst } }
                    elseif ($d -eq '$' -and $j + 1 -lt $n) {
                        if ($texto[$j + 1] -eq '(') { if (-not $error_) { $error_ = $script:EnvBashReason.CmdSubst } }
                        elseif ("$($texto[$j + 1])" -match $expandeEnDobles) { if (-not $aviso) { $aviso = $script:EnvBashReason.Expansion } }
                    }
                    elseif ($d -eq "`n") { $linea++ }
                    $j++
                }
                if (-not $cerrada) {
                    if (-not $error_) { $error_ = $script:EnvBashReason.DoubleQuote }
                    $i = $n
                    break
                }
                $i = $j + 1
                if ($i -lt $n -and $texto[$i] -notmatch '[ \t\n]') { $aviso = $script:EnvBashReason.MixedQuotes }
                continue
            }

            if ($c -eq '\') {
                if ($i + 1 -ge $n -or $texto[$i + 1] -eq "`n") {
                    if (-not $error_) { $error_ = $script:EnvBashReason.Continuation }
                    $i++
                    break
                }
                if (-not $aviso) { $aviso = $script:EnvBashReason.Backslash }
                $i += 2
                continue
            }

            if ($c -eq '`') {
                if (-not $error_) { $error_ = $script:EnvBashReason.CmdSubst }
                $i++
                continue
            }

            if ($c -eq '$' -and $i + 1 -lt $n) {
                if ($texto[$i + 1] -eq '(') {
                    if (-not $error_) { $error_ = $script:EnvBashReason.CmdSubst }
                } elseif ("$($texto[$i + 1])" -match $expande) {
                    if (-not $aviso) { $aviso = $script:EnvBashReason.Expansion }
                }
                $i++
                continue
            }

            if (';&|<>()'.Contains([string]$c)) {
                if (-not $error_) { $error_ = $script:EnvBashReason.Operator }
                $i = Skip-ToLineEnd $i
                break
            }

            $i++
        }

        if ($error_) {
            Add-Problem $inicio $clave 'error' $error_
        } elseif ($aviso) {
            Add-Problem $inicio $clave 'warn' $aviso
        }
    }

    return $hallazgos.ToArray()
}

function Format-EnvFileBashProblem {
    <#
    .SYNOPSIS
    'línea N (CLAVE): motivo', o 'línea N: motivo' si no hay una clave que se pueda mostrar.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)]$Problem)

    $donde = if ($Problem.Key) { "línea $($Problem.Line) ($($Problem.Key))" } else { "línea $($Problem.Line)" }
    return "${donde}: $($Problem.Reason)"
}

function Test-EnvFileBashSourced {
    <#
    .SYNOPSIS
    Si Manage-NodeProcess.sh va a cargar el .env del release con bash.
    .DESCRIPTION
    Solo el camino directo de pm2 lo hace ('set -a; . .env' antes de 'pm2 start'). systemd lo lee
    con EnvironmentFile=, y con un ecosystem (el generado desde runtime.env/runtime.processes, o uno
    escrito a mano que viaja con el release) pm2 toma el entorno del ecosystem y la app lee su .env.
    El ecosystem escrito a mano se busca en la carpeta del proyecto: si está ahí sin versionar, el
    release no lo lleva y el servidor toma el camino directo, donde lo cubre su propia prueba de
    carga antes de tocar el proceso.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][string]$ProcessManager,
        [Parameter(Mandatory = $true)][bool]$GeneratesEcosystem,
        [Parameter()][string]$ProjectRoot
    )

    if ($ProcessManager -ne 'pm2') { return $false }
    if ($GeneratesEcosystem) { return $false }
    if ($ProjectRoot) {
        foreach ($f in 'ecosystem.config.json', 'ecosystem.config.cjs', 'ecosystem.config.js') {
            if (Test-Path -LiteralPath (Join-Path $ProjectRoot $f)) { return $false }
        }
    }
    return $true
}

function Get-EnvFileBashCheck {
    <#
    .SYNOPSIS
    Revisa el env file local si bash lo va a cargar. $null si no aplica.
    .DESCRIPTION
    Las claves MACSS_DEPLOY_* no viajan al servidor (Remove-DeployOnlyEnvKeys), así que no se
    revisan: se reemplazan por líneas vacías para que los números de línea sigan siendo los del
    archivo que el usuario tiene que corregir.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$EnvPath,
        [Parameter(Mandatory = $true)][string]$ProcessManager,
        [Parameter(Mandatory = $true)][bool]$GeneratesEcosystem,
        [Parameter()][string]$ProjectRoot
    )

    if (-not (Test-EnvFileBashSourced -ProcessManager $ProcessManager -GeneratesEcosystem $GeneratesEcosystem -ProjectRoot $ProjectRoot)) {
        return $null
    }
    if (-not (Test-Path -LiteralPath $EnvPath)) { return $null }

    $lineas = @(Get-Content -LiteralPath $EnvPath) | ForEach-Object {
        if (@(Remove-DeployOnlyEnvKeys -Lines @("$_")).Count -eq 0) { '' } else { "$_" }
    }
    $problemas = @(Get-EnvFileBashProblem -Lines @($lineas))

    return [pscustomobject]@{
        Errors   = @($problemas | Where-Object { $_.Level -eq 'error' })
        Warnings = @($problemas | Where-Object { $_.Level -eq 'warn' })
    }
}

function Show-EnvFileBashCheck {
    <#
    .SYNOPSIS
    La fila 'Env file' de -Plan: OK, AVISO o BLOQUEANTE (ADR 0009: el plan informa, no aborta).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$EnvPath,
        [Parameter(Mandatory = $true)][string]$EnvFile,
        [Parameter(Mandatory = $true)][string]$ProcessManager,
        [Parameter(Mandatory = $true)][bool]$GeneratesEcosystem,
        [Parameter()][string]$ProjectRoot
    )

    $check = Get-EnvFileBashCheck -EnvPath $EnvPath -ProcessManager $ProcessManager `
                                  -GeneratesEcosystem $GeneratesEcosystem -ProjectRoot $ProjectRoot
    if (-not $check) { return }

    $sangria = '              '
    if ($check.Errors.Count -gt 0) {
        Write-Host "  Env file:   BLOQUEANTE: '$EnvFile' tiene $($check.Errors.Count) línea(s) que bash no carga como asignación (pm2 sin ecosystem lo carga con 'set -a; . .env'):" -ForegroundColor Red
        foreach ($p in $check.Errors) { Write-Host "$sangria$(Format-EnvFileBashProblem -Problem $p)" -ForegroundColor Red }
        Write-Host "$sangria$script:EnvBashFix" -ForegroundColor Red
        Write-Host "$sangria-Apply no procederá." -ForegroundColor Red
    } elseif ($check.Warnings.Count -eq 0) {
        Write-Host "  Env file:   OK: bash carga '$EnvFile' como asignaciones (pm2 sin ecosystem)" -ForegroundColor Green
    }
    foreach ($p in $check.Warnings) {
        Write-Host "  Env file:   AVISO: $(Format-EnvFileBashProblem -Problem $p)" -ForegroundColor Yellow
    }
}

function Assert-EnvFileBashSafe {
    <#
    .SYNOPSIS
    Guardia de -Apply y -PushShared: se niega antes de subir nada si bash no carga el env file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$EnvPath,
        [Parameter(Mandatory = $true)][string]$EnvFile,
        [Parameter(Mandatory = $true)][string]$Cmdlet,
        [Parameter(Mandatory = $true)][string]$ProcessManager,
        [Parameter(Mandatory = $true)][bool]$GeneratesEcosystem,
        [Parameter()][string]$ProjectRoot,

        # Lo que no hace, para el mensaje: -PushShared no despliega, sube el .env.
        [Parameter()][string]$Refusal = 'no despliega'
    )

    $check = Get-EnvFileBashCheck -EnvPath $EnvPath -ProcessManager $ProcessManager `
                                  -GeneratesEcosystem $GeneratesEcosystem -ProjectRoot $ProjectRoot
    if (-not $check) { return }

    foreach ($p in $check.Warnings) {
        Write-Host "  AVISO:      '$EnvFile' $(Format-EnvFileBashProblem -Problem $p)" -ForegroundColor Yellow
    }

    if ($check.Errors.Count -gt 0) {
        # En el servidor, Manage-NodeProcess.sh ya no borra el proceso si la carga falla; pero para
        # entonces 'current' apunta al release nuevo. Negarse aquí evita llegar a ese punto.
        $detalle = ($check.Errors | ForEach-Object { Format-EnvFileBashProblem -Problem $_ }) -join '; '
        throw ("$Cmdlet ${Refusal}: '$EnvFile' tiene $($check.Errors.Count) línea(s) que bash no carga como asignación " +
               "(pm2 sin ecosystem lo carga con 'set -a; . .env'): $detalle. $script:EnvBashFix")
    }
}
