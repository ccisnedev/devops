# ReleaseHelpers.ps1
# Listar los releases de una app en el servidor y volver a uno de ellos (ADR 0026).
#
# Lo común a todos los cmdlets que despliegan como <app>/releases/<release> + <app>/current:
# interpretar el sondeo, resolver 'previous', mostrar el listado con la ayuda del rollback y armar
# el plan del rollback. Lo propio de cada tipo de app (qué archivos hacen completo un release, qué
# hay que reiniciar y cómo se verifica) lo pone cada cmdlet.

function Get-MacssActor {
    <#
    .SYNOPSIS
    usuario@equipo de quien ejecuta el cmdlet, para el historial del servidor.
    .DESCRIPTION
    La cuenta del servidor es siempre la de despliegue: no dice quién hizo el cambio. Solo se
    dejan letras, dígitos y . _ - @, porque el valor viaja dentro de un script bash.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $user = @($env:USERNAME, $env:USER, [Environment]::UserName) | Where-Object { $_ } | Select-Object -First 1
    $machine = @($env:COMPUTERNAME, $env:HOSTNAME, [Environment]::MachineName) | Where-Object { $_ } | Select-Object -First 1
    $actor = "$user@$machine" -replace '[^A-Za-z0-9._@-]', '_'
    if ($actor -eq '@') { return 'desconocido' }
    return $actor
}

function Get-ReleaseScript {
    <#
    .SYNOPSIS
    Un script de releases con Release-Lib.sh antepuesto (ADR 0026).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ScriptName,
        [Parameter(Mandatory)][hashtable]$Placeholders
    )

    $lib = Get-BashScript -ScriptName 'Release-Lib.sh' -Placeholders @{}
    $body = Get-BashScript -ScriptName $ScriptName -Placeholders $Placeholders
    return ($lib.TrimEnd() + "`n`n" + $body)
}

function ConvertFrom-ReleaseListOutput {
    <#
    .SYNOPSIS
    Interpreta la salida de un sondeo List-*Releases.sh.
    .DESCRIPTION
    Devuelve Reachable = $false si la salida no trae APPDIR: el servidor no respondió o el
    sondeo no llegó a correr. Los releases salen ordenados del más reciente al más antiguo.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()][string[]]$Lines)

    $result = [ordered]@{
        Reachable    = $false
        AppDir       = ''
        HasReleases  = $true
        Current      = ''
        CurrentState = 'none'
        Previous     = ''
        HistoryCount = 0
        Releases     = @()
        Raw          = @($Lines)
    }
    $releases = [System.Collections.Generic.List[object]]::new()

    foreach ($line in @($Lines)) {
        if ($null -eq $line) { continue }
        $l = "$line".TrimEnd("`r")
        if ($l -match '^APPDIR:(.*)$') { $result.Reachable = $true; $result.AppDir = $Matches[1] }
        elseif ($l -eq 'RELEASES:none') { $result.HasReleases = $false }
        elseif ($l -match '^CURRENT:(.*)$') {
            switch ($Matches[1]) {
                'none'    { $result.CurrentState = 'none' }
                'notlink' { $result.CurrentState = 'notlink' }
                default   { $result.CurrentState = 'link'; $result.Current = $Matches[1] }
            }
        }
        elseif ($l -match '^PREVIOUS:(.*)$') { $result.Previous = $Matches[1].Trim() }
        elseif ($l -match '^HISTORY:(\d+)$') { $result.HistoryCount = [int]$Matches[1] }
        elseif ($l -match '^REL:(.*)$') {
            $f = $Matches[1] -split "`t"
            if ($f.Count -lt 6) { continue }
            $deployed = [datetime]::MinValue
            [datetime]::TryParse($f[1], [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal,
                [ref]$deployed) | Out-Null
            $releases.Add([pscustomobject]@{
                Release        = $f[0]
                DeployedAtUtc  = $deployed
                DeployedSource = $f[2]
                SizeKB         = [long]("0$($f[3])" -replace '[^\d]', '')
                Version        = $f[4]
                Problem        = if ($f[5] -eq 'ok') { '' } else { $f[5] }
                Dirty          = $f[0] -match '-dirty$'
            })
        }
    }

    $result.Releases = @($releases | Sort-Object -Property DeployedAtUtc, Release -Descending)
    return [pscustomobject]$result
}

function Resolve-RollbackTarget {
    <#
    .SYNOPSIS
    Resuelve el valor de -RollbackTo contra el listado: 'previous' o el nombre exacto de un release.
    .DESCRIPTION
    No acepta abreviaturas: el listado ya da el nombre exacto para copiarlo (ADR 0026).
    Devuelve Target vacío y un Error legible si no se puede resolver.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$List,
        [Parameter(Mandatory)][string]$RollbackTo
    )

    $value = $RollbackTo.Trim()
    if ($value -eq 'previous') {
        if (-not $List.Previous) {
            return [pscustomobject]@{
                Target = ''
                Error  = "'previous' no está definido: el historial del servidor no registra de qué release se pasó al actual. Indique el release por su nombre (-ShowReleases los lista)."
            }
        }
        $value = $List.Previous
    }

    $match = @($List.Releases | Where-Object { $_.Release -ceq $value })
    if ($match.Count -eq 0) {
        return [pscustomobject]@{
            Target = ''
            Error  = "El release '$value' no existe en el servidor. -ShowReleases lista los disponibles."
        }
    }
    return [pscustomobject]@{ Target = $value; Error = '' }
}

function Format-ReleaseSize {
    [CmdletBinding()]
    [OutputType([string])]
    param([long]$SizeKB)
    if ($SizeKB -ge 1048576) { return ('{0:0.0} GB' -f ($SizeKB / 1048576)) }
    if ($SizeKB -ge 1024) { return ('{0:0} MB' -f ($SizeKB / 1024)) }
    return "$SizeKB KB"
}

function Get-ReleaseListLines {
    <#
    .SYNOPSIS
    Las líneas que muestra -ShowReleases: la tabla, qué es 'previous' y cómo hacer el rollback.
    .DESCRIPTION
    Función pura (sin Write-Host) para poder probarla. Cada línea es @{ Text; Level }.
    Las fechas se muestran en la hora local de quien ejecuta el cmdlet.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$List,
        [Parameter(Mandatory)][string]$Cmdlet,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$EnvFile
    )

    $out = [System.Collections.Generic.List[object]]::new()
    function Add([string]$Text, [string]$Level = 'info') { $out.Add([pscustomobject]@{ Text = $Text; Level = $Level }) }

    Add "Releases de $Name en $Server ($($List.AppDir))"
    Add ''

    if (-not $List.HasReleases -or $List.Releases.Count -eq 0) {
        Add 'No hay releases en el servidor todavía.' 'warn'
        return $out.ToArray()
    }

    $width = [math]::Max(20, (($List.Releases | ForEach-Object { $_.Release.Length }) | Measure-Object -Maximum).Maximum + 2)
    Add (("{0,-$width}{1,-20}{2,-9}{3}" -f 'Release', 'Desplegado', 'Tamaño', 'Estado'))
    foreach ($r in $List.Releases) {
        $when = if ($r.DeployedAtUtc -eq [datetime]::MinValue) { '?' } else {
            $r.DeployedAtUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm')
        }
        if ($r.DeployedSource -eq 'mtime') { $when += '*' }
        $marks = @()
        if ($r.Release -ceq $List.Current) { $marks += '← current' }
        if ($List.Previous -and $r.Release -ceq $List.Previous) { $marks += '← previous' }
        if ($r.Problem) { $marks += "incompleto ($($r.Problem))" }
        if ($r.Dirty) { $marks += 'dirty' }
        $level = if ($r.Problem) { 'warn' } elseif ($r.Release -ceq $List.Current) { 'ok' } else { 'info' }
        Add ("{0,-$width}{1,-20}{2,-9}{3}" -f $r.Release, $when, (Format-ReleaseSize $r.SizeKB), ($marks -join ', ')) $level
    }

    Add ''
    if ($List.CurrentState -eq 'notlink') {
        Add "current: no es un symlink; el sitio no se publicó con el módulo y no se puede volver atrás con él." 'warn'
    } elseif ($List.CurrentState -eq 'none') {
        Add 'current: no existe; ningún release está activo.' 'warn'
    } else {
        Add "current:  $($List.Current)"
    }
    if ($List.Previous) {
        Add "previous: $($List.Previous) (el release del que se salió en el último cambio)"
    } else {
        Add 'previous: sin historial todavía; para volver atrás indique el release por su nombre.' 'muted'
    }
    if (@($List.Releases | Where-Object { $_.DeployedSource -eq 'mtime' }).Count -gt 0) {
        Add '* fecha de la carpeta: el release es anterior al historial y la fecha puede no ser la del despliegue.' 'muted'
    }

    Add ''
    if ($List.Previous) {
        Add 'Para volver al release anterior:'
        Add "  $Cmdlet -EnvFile $EnvFile -RollbackTo previous -Plan"
    }
    Add 'Para volver a un release concreto:'
    Add "  $Cmdlet -EnvFile $EnvFile -RollbackTo <release> -Plan"
    Add 'Revise el plan y repita con -Apply para hacerlo.' 'muted'

    return $out.ToArray()
}

function Show-ReleaseList {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object[]]$Lines)

    Write-Host ''
    foreach ($l in $Lines) {
        $color = switch ($l.Level) { 'ok' { 'Green' } 'warn' { 'Yellow' } 'error' { 'Red' } 'muted' { 'DarkGray' } default { 'White' } }
        Write-Host "  $($l.Text)" -ForegroundColor $color
    }
    Write-Host ''
}

function ConvertTo-RollbackPlan {
    <#
    .SYNOPSIS
    El plan de un -RollbackTo: de qué release a cuál, si se puede y qué hará -Apply.
    .DESCRIPTION
    Función pura. Devuelve el plan común (New-DeployPlan) más From, RollbackTarget y NoOp. Las filas de
    nivel 'error' bloquean el -Apply (Get-DeployPlanBlocker).
    .PARAMETER Actions
    Los pasos propios del tipo de app (reiniciar, verificar...), después de mover 'current'.
    .PARAMETER Notes
    Avisos propios del tipo de app, que se muestran en la sección Cambio.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$List,
        [Parameter(Mandatory)][string]$RollbackTo,
        [Parameter(Mandatory)][string]$Cmdlet,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$IP,
        [string[]]$Actions = @(),
        [hashtable]$Notes = @{}
    )

    $destino = [ordered]@{ 'Servidor' = "$Server ($IP)" }
    $cambio = [ordered]@{}
    $from = $List.Current
    $target = ''
    $noOp = $false

    if (-not $List.Reachable) {
        $destino['Estado'] = New-DeployPlanRow 'el servidor no respondió al sondeo de releases' 'error'
    } else {
        $destino['Carpeta'] = $List.AppDir
        if (-not $List.HasReleases -or $List.Releases.Count -eq 0) {
            $cambio['Releases'] = New-DeployPlanRow 'no hay releases en el servidor' 'error'
        } elseif ($List.CurrentState -ne 'link') {
            $why = if ($List.CurrentState -eq 'notlink') { "'current' no es un symlink: el sitio no lo publicó el módulo" } else { "no hay 'current': ningún release está activo" }
            $cambio['Actual'] = New-DeployPlanRow $why 'error'
        } else {
            $cambio['Actual'] = $from
            $resolved = Resolve-RollbackTarget -List $List -RollbackTo $RollbackTo
            if ($resolved.Error) {
                $cambio['Destino'] = New-DeployPlanRow $resolved.Error 'error'
            } else {
                $target = $resolved.Target
                $label = if ($RollbackTo.Trim() -eq 'previous') { "$target (previous)" } else { $target }
                $info = $List.Releases | Where-Object { $_.Release -ceq $target } | Select-Object -First 1
                if ($target -ceq $from) {
                    $noOp = $true
                    $cambio['Destino'] = New-DeployPlanRow "$label — ya es el release activo; no hay nada que hacer" 'ok'
                } elseif ($info.Problem) {
                    $cambio['Destino'] = New-DeployPlanRow "$label — incompleto: $($info.Problem)" 'error'
                } else {
                    $cambio['Destino'] = New-DeployPlanRow $label 'ok'
                    if ($info.Dirty) {
                        $cambio['Dirty'] = New-DeployPlanRow 'el release destino se publicó con cambios sin commitear: su contenido no corresponde a ningún commit' 'warn'
                    }
                }
            }
        }
    }
    foreach ($k in $Notes.Keys) { $cambio[$k] = $Notes[$k] }

    $steps = @()
    if ($target -and -not $noOp) {
        $steps += "Validar en el servidor que $target esté completo y que 'current' siga en $from"
        $steps += "Mover 'current' → $target en un solo paso y registrarlo en el historial"
        $steps += $Actions
        $steps += "Si la verificación falla, volver a $from y reportarlo"
    }

    $plan = New-DeployPlan -Cmdlet "$Cmdlet -RollbackTo" -Target "$Server ($IP)" `
        -Sections ([ordered]@{ 'Destino' = $destino; 'Cambio' = $cambio }) -Actions $steps
    $plan | Add-Member -NotePropertyName From -NotePropertyValue $from
    $plan | Add-Member -NotePropertyName RollbackTarget -NotePropertyValue $target
    $plan | Add-Member -NotePropertyName NoOp -NotePropertyValue $noOp
    return $plan
}
