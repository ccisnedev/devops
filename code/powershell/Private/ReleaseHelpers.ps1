# ReleaseHelpers.ps1
# Listar los releases de una app en el servidor y volver a uno de ellos (ADR 0026).
#
# Lo común a todos los cmdlets que despliegan como <app>/releases/<release> + <app>/current:
# interpretar el sondeo, resolver 'previous', mostrar el listado con la ayuda del rollback, armar
# el plan del rollback y llevarlo a cabo (Invoke-ReleaseCommand: sondeo -> plan -> confirmación ->
# mover 'current' -> verificar -> volver si no verifica). Lo propio de cada tipo de app lo pone
# cada cmdlet: qué hace completo un release (ReleaseCheck-<tipo>.sh), qué muestra el plan además
# de lo común, qué hay que reiniciar y cómo se verifica.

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
    .DESCRIPTION
    Con -Kind, entre la biblioteca y el script va el chequeo de ese tipo de app
    (ReleaseCheck-<Kind>.sh), que define qué hace completo un release. List-Releases.sh y
    Switch-Release.sh lo necesitan; los scripts de instalación, no. Los placeholders se
    reemplazan en todas las partes.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ScriptName,
        [Parameter(Mandatory)][hashtable]$Placeholders,
        [ValidateSet('StaticWeb', 'NodeApi')][string]$Kind
    )

    $parts = @(Get-BashScript -ScriptName 'Release-Lib.sh' -Placeholders $Placeholders)
    if ($Kind) { $parts += Get-BashScript -ScriptName "ReleaseCheck-$Kind.sh" -Placeholders $Placeholders }
    $parts += Get-BashScript -ScriptName $ScriptName -Placeholders $Placeholders
    $head = @($parts | Select-Object -SkipLast 1 | ForEach-Object { $_.TrimEnd() })
    return (@($head) + $parts[-1]) -join "`n`n"
}

function ConvertFrom-ReleaseListOutput {
    <#
    .SYNOPSIS
    Interpreta la salida de un sondeo List-Releases.sh.
    .DESCRIPTION
    Devuelve Reachable = $false si la salida no trae APPDIR: el servidor no respondió o el
    sondeo no llegó a correr. Los releases salen ordenados del más reciente al más antiguo.
    Las líneas DETAIL: del tipo de app quedan en el Details (hashtable) de cada release.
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
    $details = @{}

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
            # La séptima columna (la última vez que fue current, ADR 0033) no viene de un servidor
            # sondeado con un List-Releases.sh anterior.
            $active = [datetime]::MinValue
            if ($f.Count -ge 7 -and $f[6]) {
                [datetime]::TryParse($f[6], [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal,
                    [ref]$active) | Out-Null
            }
            $releases.Add([pscustomobject]@{
                Release        = $f[0]
                DeployedAtUtc  = $deployed
                DeployedSource = $f[2]
                SizeKB         = [long]("0$($f[3])" -replace '[^\d]', '')
                Version        = $f[4]
                Problem        = if ($f[5] -eq 'ok') { '' } else { $f[5] }
                Dirty          = $f[0] -match '-dirty$'
                Details        = @{}
                LastActiveUtc  = $active
            })
        }
        elseif ($l -match '^DETAIL:([^\t]+)\t([^\t]+)\t?(.*)$') {
            if (-not $details.ContainsKey($Matches[1])) { $details[$Matches[1]] = @{} }
            $details[$Matches[1]][$Matches[2]] = $Matches[3]
        }
    }
    foreach ($r in $releases) {
        if ($details.ContainsKey($r.Release)) { $r.Details = $details[$r.Release] }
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

function Format-PowerShellArgument {
    <#
    .SYNOPSIS
    Un valor escrito como argumento de PowerShell, para los comandos que el módulo sugiere.
    .DESCRIPTION
    Tal cual si PowerShell lo lee como una sola palabra con ese mismo texto (.env.production,
    C:\deploy\.env); si no, entre comillas simples con la comilla doblada, que no expanden nada.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Value)
    if ($Value -match '^(?!\.\d)[\p{L}_./\\][\w./\\:+-]*$') { return $Value }
    return "'" + $Value.Replace("'", "''") + "'"
}

function Format-BashArgument {
    <#
    .SYNOPSIS
    Un valor escrito como una palabra de bash, para los comandos que el módulo sugiere correr en el
    servidor.
    .DESCRIPTION
    Tal cual si bash lo lee como una sola palabra sin expandir nada (/opt/app/api/releases/v1.0.2);
    si no, entre comillas simples, con cada comilla simple escrita como '\''.

    Nunca escribe una comilla doble: el comando remoto se pega en PowerShell como un argumento de
    ssh.exe, y Windows PowerShell 5.1 no escapa la comilla doble de un argumento al pasárselo a un
    programa (pwsh 7 sí), así que bash lo recibiría partido. Un valor que la tiene va en la forma
    $'...' de bash con \x22 (y \x27 para ', \x5c para \): sin comillas dobles, 5.1 y 7 le pasan a
    ssh.exe el mismo texto. Exige que el shell del usuario en el servidor sea bash.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Value)
    if ($Value -cmatch '^[A-Za-z0-9_./:@%+,-]+$') { return $Value }
    if ($Value.Contains('"')) {
        return "`$'" + $Value.Replace('\', '\x5c').Replace("'", '\x27').Replace('"', '\x22') + "'"
    }
    return "'" + $Value.Replace("'", "'\''") + "'"
}

function Format-SshCommand {
    <#
    .SYNOPSIS
    El comando 'ssh <alias> <comando remoto>' que se puede copiar y pegar en PowerShell.
    .DESCRIPTION
    El comando remoto ya viene escrito para bash (con Format-BashArgument en cada valor); aquí va
    como un solo argumento de PowerShell, para que llegue entero al servidor. Sin comillas dobles
    (Format-BashArgument no las escribe), se pega igual en pwsh 7 y en Windows PowerShell 5.1.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$Command
    )
    return "ssh $(Format-PowerShellArgument $Server) $(Format-PowerShellArgument $Command)"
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
        [Parameter(Mandatory)][string]$EnvFile,
        # La selección de la retención (Select-ReleasesToPrune), para marcar lo que borraría
        # -PruneReleases. Sin ella, el listado de siempre.
        $Prune = $null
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
        $pruned = $Prune -and @($Prune.Delete.Release) -ccontains $r.Release
        if ($pruned) { $marks += 'se borra con -PruneReleases' }
        if ($Prune -and -not $pruned) {
            $use = @($Prune.Retained | Where-Object { $_.Release -ceq $r.Release } | ForEach-Object { $_.Reasons } |
                Where-Object { $_ -like 'en uso:*' })
            if ($use.Count -gt 0) { $marks += 'en uso' }
        }
        $level = if ($r.Problem -or $pruned) { 'warn' } elseif ($r.Release -ceq $List.Current) { 'ok' } else { 'info' }
        Add ("{0,-$width}{1,-20}{2,-9}{3}" -f $r.Release, $when, (Format-ReleaseSize $r.SizeKB), ($marks -join ', ')) $level
    }

    Add ''
    if ($List.CurrentState -eq 'notlink') {
        Add "current: no es un symlink; la app no se publicó con el módulo y no se puede volver atrás con él." 'warn'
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
    # Carpetas releases/.prune-* de un borrado de la retención (ADR 0033): no son releases.
    foreach ($raw in @($List.Raw)) {
        if ("$raw".TrimEnd("`r") -match '^STALE:([^\t]+)\t(\d*)\t(alive|dead)$') {
            $state = if ($Matches[3] -eq 'alive') { 'se está borrando' } else {
                "un borrado que no terminó; lo barre la próxima retención o $Cmdlet -PruneReleases" }
            Add "a medio borrar: $($Matches[1]) ($(Format-ReleaseSize ([long]"0$($Matches[2])")), $state)" 'warn'
        }
    }

    Add ''
    $envArg = Format-PowerShellArgument $EnvFile
    if ($List.Previous) {
        Add 'Para volver al release anterior:'
        Add "  $Cmdlet -EnvFile $envArg -RollbackTo previous -Plan"
    }
    Add 'Para volver a un release concreto:'
    Add "  $Cmdlet -EnvFile $envArg -RollbackTo <release> -Plan"
    Add 'Revise el plan y repita con -Apply para hacerlo.' 'muted'

    if ($Prune) {
        Add ''
        if ($Prune.Blocked) {
            Add "Retención (releases.keep: $($Prune.Keep)): no se borraría ninguno: $($Prune.Blocked)." 'warn'
        } elseif (@($Prune.Delete).Count -eq 0) {
            Add "Retención (releases.keep: $($Prune.Keep)): no sobra ningún release." 'muted'
        } else {
            Add ("Retención (releases.keep: $($Prune.Keep)): sobran $(@($Prune.Delete).Count) release(s), " +
                "$(Format-ReleaseSize $Prune.FreedKB). Para ver el plan del borrado:")
            Add "  $Cmdlet -EnvFile $envArg -PruneReleases"
        }
    }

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
        [System.Collections.IDictionary]$Notes = @{}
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
            $why = if ($List.CurrentState -eq 'notlink') { "'current' no es un symlink: la app no la publicó el módulo" } else { "no hay 'current': ningún release está activo" }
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

function Invoke-ReleaseCommand {
    <#
    .SYNOPSIS
    -ShowReleases y -RollbackTo de un cmdlet que despliega como <app>/releases + <app>/current (ADR 0026).
    .DESCRIPTION
    El flujo común a todos los tipos de app: sondear (List-Releases.sh), mostrar el listado o el
    plan, pedir confirmación, mover 'current' (Switch-Release.sh), verificar y, si no verifica,
    volver al release en que estaba. No compila ni mira el árbol git: el destino ya está en el
    servidor. -RollbackTo sin -Apply solo muestra el plan.

    Lo propio de cada tipo de app entra por parámetro. Los bloques reciben por parámetro todo lo
    que usan; $Context lo arma el cmdlet y se les pasa tal cual.
    .PARAMETER Kind
    El chequeo que hace completo un release: ReleaseCheck-<Kind>.sh.
    .PARAMETER PlanDetails
    { param($List, $Target, $Context) } -> @{ Notes = <filas>; Actions = <pasos>;
    SwitchPlaceholders = <opcional> }: lo que el plan muestra además de lo común y, en
    SwitchPlaceholders, lo que vio del destino y el servidor debe confirmar antes de mover
    'current' (solo en el cambio al destino, no en la vuelta). $Target llega vacío si no habrá
    cambio (destino no resuelto, incompleto o ya activo).
    .PARAMETER AfterSwitch
    { param($Release, $Info, $Context) } -> @{ Level; Text }: lo que se hace después de mover
    'current' (reiniciar, verificar). Level ok o warn = verificó. Una excepción cuenta como fallo.
    .PARAMETER AfterRevert
    Igual que AfterSwitch, después de la vuelta automática. Sin él, la vuelta termina al mover
    'current' (un sitio estático no tiene nada que reiniciar).
    .PARAMETER ManualRestart
    { param($Release, $Info, $Context) } -> texto: cómo dejar corriendo $Release a mano, para el
    error de cuando también falla la vuelta.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('ShowReleases', 'RollbackPlan', 'RollbackApply')][string]$Mode,
        [Parameter(Mandatory)][string]$Cmdlet,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)]$Ssh,
        [Parameter(Mandatory)][string]$AppDir,
        [Parameter(Mandatory)][ValidateSet('StaticWeb', 'NodeApi')][string]$Kind,
        [Parameter(Mandatory)][string]$EnvFile,
        [Parameter(Mandatory)][string]$ProjectRoot,
        [string]$RollbackTo = '',
        [switch]$AutoApprove,
        [hashtable]$CheckPlaceholders = @{},
        [hashtable]$SwitchPlaceholders = @{},
        [scriptblock]$PlanDetails,
        [Parameter(Mandatory)][scriptblock]$AfterSwitch,
        [scriptblock]$AfterRevert,
        [scriptblock]$ManualRestart,
        $Context,
        [int]$Keep = 0,
        [string]$Unit = ''
    )

    $sshArgs = @{ User = $Ssh.User; IP = $Ssh.HostName; Port = $Ssh.Port; KeyPath = $Ssh.IdentityFile }
    $prefix = $Kind.ToLowerInvariant()

    # Con releases.keep, -ShowReleases marca lo que borraría -PruneReleases (ADR 0033): el sondeo
    # también mira qué releases están en uso.
    $listPlaceholders = @{ '__APP_DIR__' = $AppDir } + $CheckPlaceholders
    $withPrune = $Mode -eq 'ShowReleases' -and $Keep -ge 2
    if ($withPrune) { $listPlaceholders['__USAGE__'] = '1'; $listPlaceholders['__UNIT__'] = $Unit }
    $listScript = Get-ReleaseScript -ScriptName 'List-Releases.sh' -Kind $Kind -Placeholders $listPlaceholders
    $lines = Invoke-RemoteScriptCapture -ScriptContent $listScript @sshArgs -ScriptPrefix "psdevops_list_${prefix}_"
    $list = ConvertFrom-ReleaseListOutput -Lines $lines

    if ($Mode -eq 'ShowReleases') {
        if (-not $list.Reachable) {
            throw "El servidor '$Server' no respondió al sondeo de releases:`n  $((@($lines) | Select-Object -Last 5) -join "`n  ")"
        }
        $prune = if ($withPrune) {
            Select-ReleasesToPrune -List $list -Keep $Keep -Usage (ConvertFrom-ReleaseUsageOutput -Lines $lines)
        } else { $null }
        Show-ReleaseList -Lines (Get-ReleaseListLines -List $list -Cmdlet $Cmdlet -Name $Name -Server $Server -EnvFile $EnvFile -Prune $prune)
        return
    }

    # Lo propio del tipo de app (diferencias de configuración, puerto...) solo tiene sentido para
    # un destino al que de verdad se va a ir.
    $planTarget = ''
    if ($list.Reachable -and $list.CurrentState -eq 'link') {
        $resolved = Resolve-RollbackTarget -List $list -RollbackTo $RollbackTo
        $resolvedInfo = $list.Releases | Where-Object { $_.Release -ceq $resolved.Target } | Select-Object -First 1
        if ($resolved.Target -and $resolved.Target -cne $list.Current -and -not $resolvedInfo.Problem) {
            $planTarget = $resolved.Target
        }
    }
    $details = if ($PlanDetails) { & $PlanDetails $list $planTarget $Context } else { $null }
    $notes = if ($details -and $details.Notes) { $details.Notes } else { @{} }
    $actions = if ($details -and $details.Actions) { @($details.Actions) } else { @() }

    $rollbackPlan = ConvertTo-RollbackPlan -List $list -RollbackTo $RollbackTo -Cmdlet $Cmdlet `
        -Server $Server -IP $Ssh.HostName -Actions $actions -Notes $notes

    if ($Mode -eq 'RollbackPlan') {
        Write-Host "  Modo: SOLO REPORTE (no se realizarán cambios)" -ForegroundColor Yellow
        Show-DeployPlan -Plan $rollbackPlan
        if (-not $rollbackPlan.NoOp -and @(Get-DeployPlanBlocker -Plan $rollbackPlan).Count -eq 0) {
            Write-Host "  Para hacerlo: $Cmdlet -EnvFile $(Format-PowerShellArgument $EnvFile) -RollbackTo $(Format-PowerShellArgument $RollbackTo) -Apply" -ForegroundColor Cyan
        }
        $reportPath = Save-DeployPlan -Plan $rollbackPlan -ProjectRoot $ProjectRoot
        Write-Host "  Reporte del plan: $reportPath" -ForegroundColor DarkGray
        Write-Host ""
        return
    }

    Show-DeployPlan -Plan $rollbackPlan
    $blockers = @(Get-DeployPlanBlocker -Plan $rollbackPlan)
    if ($blockers.Count -gt 0) {
        throw ("No se puede volver atrás: $($blockers.Count) problema(s):`n  - " + ($blockers -join "`n  - "))
    }
    $from = $rollbackPlan.From
    $target = $rollbackPlan.RollbackTarget
    if ($rollbackPlan.NoOp) {
        Write-Host "  $target ya es el release activo: no hay nada que hacer." -ForegroundColor Green
        Write-Host ""
        return [pscustomobject]@{ From = $from; To = $target; Changed = $false; Verified = $true }
    }

    if (-not (Confirm-MacssChange -Action "Volver $Name de $from a $target en '$Server'" -AutoApprove:$AutoApprove)) {
        Write-Host "  Rollback cancelado." -ForegroundColor Yellow
        return
    }

    $switchBase = @{ '__APP_DIR__' = $AppDir; '__ACTOR__' = (Get-MacssActor) } + $CheckPlaceholders + $SwitchPlaceholders
    # Lo que el plan vio del destino y el servidor confirma antes de mover 'current' (el PORT de
    # una API): solo para ir al destino; la vuelta automática no se condiciona.
    $planSwitch = if ($details -and $details.SwitchPlaceholders) { $details.SwitchPlaceholders } else { @{} }
    # -> @{ Code; Current }: Current es lo que el servidor dice de 'current' al salir con un código
    # distinto de 0 (el release, notlink, none o unreadable); vacío si no llegó a decirlo.
    $invokeSwitch = {
        param([string]$To, [string]$Expected, [string]$Action, [hashtable]$Confirm = @{})
        $p = $switchBase + $Confirm
        $p['__TARGET__'] = $To
        $p['__EXPECTED_CURRENT__'] = $Expected
        $p['__ACTION__'] = $Action
        $s = Get-ReleaseScript -ScriptName 'Switch-Release.sh' -Kind $Kind -Placeholders $p
        $said = $null
        $code = Invoke-RemoteScript -ScriptContent $s @sshArgs -ScriptPrefix "psdevops_switch_${prefix}_" -InformationVariable said
        $now = @($said | ForEach-Object { "$($_.MessageData)" } | Where-Object { $_ -match '^CURRENT:' }) | Select-Object -Last 1
        [pscustomobject]@{ Code = $code; Current = if ($now) { $now.Substring('CURRENT:'.Length) } else { '' } }
    }
    # Lo que dijo el servidor de 'current' al negarse a moverlo; $Unknown si no lo dijo (ssh no
    # llegó a correr el script).
    $describeCurrent = {
        param([string]$Current, [string]$Unknown)
        switch ($Current) {
            ''           { $Unknown }
            'notlink'    { "'current' ya no es un symlink, según el servidor." }
            'none'       { "'current' no existe, según el servidor." }
            'unreadable' { "El servidor no pudo leer a qué apunta 'current'." }
            default      { "'current' apunta a $Current, según el servidor." }
        }
    }
    # El paso del tipo de app, con su resultado normalizado: una excepción o un bloque que no
    # devuelve nada es un fallo, no un verde.
    $invokeStep = {
        param([scriptblock]$Step, [string]$Release)
        $info = $list.Releases | Where-Object { $_.Release -ceq $Release } | Select-Object -First 1
        try {
            $out = @(& $Step $Release $info $Context)
            $r = if ($out.Count -gt 0) { $out[-1] } else { $null }
        } catch {
            $r = [pscustomobject]@{ Level = 'error'; Text = $_.Exception.Message }
        }
        if (-not $r -or -not $r.Level) { $r = [pscustomobject]@{ Level = 'error'; Text = 'la verificación no devolvió un resultado' } }
        return $r
    }

    Write-Host "  Moviendo 'current' a $target..." -ForegroundColor Cyan
    $switched = & $invokeSwitch $target $from 'rollback' $planSwitch
    if ($switched.Code -ne 0) {
        $why = switch ($switched.Code) {
            3  { "'current' cambió desde el plan; repita -Plan" }
            4  { 'el release destino no existe, está incompleto o cambió desde el plan' }
            75 { 'otra operación (despliegue o rollback) está en curso' }
            default { "el script terminó con código $($switched.Code)" }
        }
        $state = & $describeCurrent $switched.Current "El release activo sigue siendo $from."
        throw "No se movió 'current' ($why). $state"
    }

    $check = & $invokeStep $AfterSwitch $target
    if ($check.Level -in 'ok', 'warn') {
        $color = if ($check.Level -eq 'ok') { 'Green' } else { 'Yellow' }
        Write-Host "  $(if ($check.Level -eq 'ok') { 'OK' } else { 'AVISO' }): $($check.Text)" -ForegroundColor $color
        Write-Host ""
        Write-Host "  Vuelto a: $Name $target (antes: $from)" -ForegroundColor Green
        Write-Host "  Para deshacerlo: $Cmdlet -EnvFile $(Format-PowerShellArgument $EnvFile) -RollbackTo previous -Plan" -ForegroundColor DarkGray
        Write-Host ""
        return [pscustomobject]@{ From = $from; To = $target; Changed = $true; Verified = $true }
    }

    Write-Host "  FALLO: $($check.Text)" -ForegroundColor Red
    Write-Host "  Volviendo a $from..." -ForegroundColor Yellow
    $fromInfo = $list.Releases | Where-Object { $_.Release -ceq $from } | Select-Object -First 1
    $restartHint = if ($ManualRestart) { "$(& $ManualRestart $from $fromInfo $Context)" } else { '' }
    $sudo = if ("$($SwitchPlaceholders['__USE_SUDO__'])" -eq '1') { 'sudo ' } else { '' }
    $tmpLink = Format-BashArgument "$AppDir/current.tmp"
    $manualLink = Format-SshCommand -Server $Server -Command ("${sudo}ln -sfn $(Format-BashArgument "$AppDir/releases/$from") $tmpLink && " +
        "${sudo}mv -T $tmpLink $(Format-BashArgument "$AppDir/current")")
    $reverted = & $invokeSwitch $from $target 'revert'
    if ($reverted.Code -ne 0) {
        $why = switch ($reverted.Code) {
            3  { ": otra operación movió 'current' después del cambio a $target" }
            4  { ": el release $from ya no existe o está incompleto" }
            75 { ': otra operación (despliegue o rollback) está en curso' }
            default { '' }
        }
        $state = & $describeCurrent $reverted.Current "'current' puede estar en $target."
        $msg = "El rollback a $target no verificó ($($check.Text)) y la vuelta a $from también falló (código $($reverted.Code)$why). " +
               "$state Para dejarlo en $from a mano: $manualLink"
        if ($restartHint) { $msg += " y después: $restartHint" }
        throw $msg
    }
    if (-not $AfterRevert) {
        throw "El rollback a $target no verificó ($($check.Text)). Se volvió a $from, que es lo que se sirve ahora."
    }

    $again = & $invokeStep $AfterRevert $from
    if ($again.Level -notin 'ok', 'warn') {
        $msg = "El rollback a $target no verificó ($($check.Text)). 'current' volvió a $from, pero $from tampoco " +
               "verificó después de la vuelta ($($again.Text)): la app puede no estar respondiendo. " +
               "Para fijar 'current' en $from a mano: $manualLink"
        if ($restartHint) { $msg += " y para levantarla: $restartHint" }
        throw $msg
    }
    Write-Host "  OK: $($again.Text)" -ForegroundColor Green
    throw "El rollback a $target no verificó ($($check.Text)). Se volvió a $from, que es lo que corre ahora (reiniciado y verificado)."
}
