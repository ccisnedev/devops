# ReleaseRetention.ps1
# Retención de releases: releases.keep en publish.yaml (ADR 0033).
#
# Sin retención, cada despliegue deja un release más en <app>/releases y nadie los borra. Con
# releases.keep: N, después de un despliegue que verificó se borran los más viejos hasta que
# queden N, y -PruneReleases hace lo mismo sin desplegar (para limpiar lo que ya se juntó).
#
# El reparto:
#   - qué se borra lo decide Select-ReleasesToPrune, una función pura, con el sondeo de
#     List-Releases.sh (__USAGE__=1: también qué releases usa un proceso, pm2 o systemd). El plan
#     (-Plan, -PruneReleases) y el borrado usan el mismo cálculo (ADR 0009);
#   - el borrado lo hace Prune-Releases.sh, con su propio ssh y bajo el bloqueo de la app, y antes
#     vuelve a comprobar todo (current, previous, el uso, que el nombre sea una carpeta real de
#     releases/): entre el sondeo y el borrado pudo cambiar algo;
#   - después de un despliegue, un fallo de la retención no tira el despliegue: avisa y dice cómo
#     repetirla (Invoke-PostDeployPrune). -PruneReleases sí falla: es lo único que hace.
#
# Nunca se borra: current, previous (el destino de -RollbackTo previous; sin historial, el release
# más reciente después de current, 'previous probable'), el release recién desplegado, uno que usa
# algo que corre o que puede volver a arrancar (un proceso con su directorio, un archivo abierto o
# una ruta en su línea de comando dentro del release, también por <app>/current si 'current' se
# movió después; un proceso de pm2, corra o no, o del dump de 'pm2 resurrect'; la unidad de
# systemd), ni lo que no es un release del módulo (un nombre que no escribe, un symlink). Los
# protegidos cuentan dentro de keep, salvo lo que no es un release del módulo. Si 'current' no
# apunta exactamente a releases/<release>, no se borra nada.

function Resolve-ReleaseRetention {
    <#
    .SYNOPSIS
    releases.keep de publish.yaml: cuántos releases conservar, o 0 si no hay retención.
    .DESCRIPTION
    Sin la clave (o sin la sección 'releases') no hay retención: no se borra nada, como antes de
    que existiera. Si se declara, tiene que ser un entero de YAML >= 2: current y el anterior,
    para que siempre quede a qué volver. Un valor entre comillas ('5'), un booleano o un decimal
    fallan aquí, antes de tocar el servidor.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([AllowNull()]$PublishConfig)

    if ($null -eq $PublishConfig) { return 0 }
    $releases = $PublishConfig.releases
    if ($null -eq $releases) { return 0 }
    if ($releases -isnot [System.Collections.IDictionary]) {
        throw "'releases' en publish.yaml tiene que ser una sección con 'keep', por ejemplo:`n  releases:`n    keep: 5"
    }
    if (-not $releases.Contains('keep') -or $null -eq $releases['keep']) { return 0 }

    $v = $releases['keep']
    $isInteger = $v -is [int] -or $v -is [long] -or $v -is [int16] -or $v -is [byte] -or
        $v -is [System.Numerics.BigInteger]
    if (-not $isInteger) {
        $found = if ($v -is [string]) { "'$v' (un texto; sin comillas es un número)" } else { "un valor de tipo $($v.GetType().Name)" }
        throw "releases.keep en publish.yaml tiene que ser un número entero, por ejemplo 'keep: 5'. Se encontró: $found."
    }
    if ($v -lt 2) {
        throw ("releases.keep en publish.yaml es $v y el mínimo es 2: current y el release anterior, para que " +
            "siempre quede a qué volver con -RollbackTo previous. Para no borrar nunca, quite la clave.")
    }
    if ($v -gt [int]::MaxValue) { return [int]::MaxValue }
    return [int]$v
}

function Test-ReleaseNameForPrune {
    <#
    .SYNOPSIS
    Puro: si un nombre tiene la forma de los que escribe el módulo (Get-ReleaseId: v1.2.3+abc1234,
    v1.2.3-rc.1+abc1234-dirty, v1.2.3 sin git).
    .DESCRIPTION
    La retención solo borra esos: una carpeta que alguien dejó en releases/ con otro nombre
    (backup_2024, old) no se toca ni ocupa un lugar de keep. Es la misma regla que
    macss_valid_release_name de Release-Lib.sh.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string]$Name)
    return ($Name.Length -le 200 -and $Name -cmatch '^v[0-9][A-Za-z0-9.+-]*$')
}

function Test-ReleaseNameSafe {
    # Puro: un nombre que se puede pasar al script del servidor sin comillas ni rutas (current o
    # el recién desplegado, que no se borran: basta con que sea un solo componente de ruta seguro).
    param([AllowEmptyString()][string]$Name)
    return ($Name.Length -le 200 -and $Name -cmatch '^[A-Za-z0-9][A-Za-z0-9._+-]*$')
}

function ConvertFrom-ReleaseUsageOutput {
    <#
    .SYNOPSIS
    Interpreta las líneas INUSE:/USAGE: del sondeo de uso (macss_releases_in_use).
    .DESCRIPTION
    InUse: hashtable release -> descripciones (qué lo usa). Known solo si el sondeo terminó
    (USAGE:ok) y no dijo que algo no se pudo mirar (USAGE:unknown): sin eso, la retención no
    borra nada. CurrentProblem: adónde llega 'current' si no apunta exactamente a
    releases/<release> (CURRENTPATH:bad). Symlinks: las entradas de releases/ que son symlinks
    (LINKREL). Stale: las carpetas .prune-* de un borrado anterior, @{ Name; SizeKB; Live }.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()][string[]]$Lines)

    $inUse = @{}
    $ok = $false
    $why = ''
    $currentProblem = ''
    $symlinks = [System.Collections.Generic.List[string]]::new()
    $stale = [System.Collections.Generic.List[object]]::new()
    foreach ($line in @($Lines)) {
        if ($null -eq $line) { continue }
        $l = "$line".TrimEnd("`r")
        if ($l -match '^INUSE:([^\t]+)\t(.*)$') {
            if (-not $inUse.ContainsKey($Matches[1])) { $inUse[$Matches[1]] = [System.Collections.Generic.List[string]]::new() }
            $inUse[$Matches[1]].Add($Matches[2])
        }
        elseif ($l -eq 'USAGE:ok') { $ok = $true }
        elseif ($l -match '^CURRENTPATH:bad\t?(.*)$') { $currentProblem = if ($Matches[1]) { $Matches[1] } else { '?' } }
        elseif ($l -match '^LINKREL:(.+)$') { $symlinks.Add($Matches[1]) }
        elseif ($l -match '^STALE:([^\t]+)\t(\d*)\t(alive|dead)$') {
            $stale.Add([pscustomobject]@{ Name = $Matches[1]; SizeKB = [long]"0$($Matches[2])"; Live = ($Matches[3] -eq 'alive') })
        }
        elseif ($l -match '^USAGE:unknown\t?(.*)$') { $why = if ($Matches[1]) { $Matches[1] } else { 'sin detalle' } }
    }
    $flat = @{}
    foreach ($k in $inUse.Keys) { $flat[$k] = $inUse[$k].ToArray() }
    return [pscustomobject]@{
        Known          = ($ok -and -not $why)
        InUse          = $flat
        Why            = if ($why) { $why } elseif (-not $ok) { 'el sondeo de uso no terminó' } else { '' }
        CurrentProblem = $currentProblem
        Symlinks       = $symlinks.ToArray()
        Stale          = $stale.ToArray()
    }
}

function Get-ReleaseActivity {
    # La última vez que el release estuvo en uso según el servidor: la última vez que fue current
    # (deploy, rollback o revert) o, si el historial no la tiene, la fecha de despliegue.
    param($Release)
    $active = if ($Release.PSObject.Properties['LastActiveUtc']) { $Release.LastActiveUtc } else { [datetime]::MinValue }
    if ($active -gt $Release.DeployedAtUtc) { return $active }
    return $Release.DeployedAtUtc
}

function Select-ReleasesToPrune {
    <#
    .SYNOPSIS
    Puro: qué releases borra la retención y cuáles conserva, y por qué.
    .DESCRIPTION
    Los releases se ordenan por la última vez que estuvieron en uso (la última vez que fueron
    current según el historial; si no, la fecha de despliegue), del más reciente al más viejo.
    Primero se conservan los protegidos: current, previous (sin historial, el más reciente
    después de current: 'previous probable'), los de -Protect (el recién desplegado), los que
    están en uso, y lo que no es un release del módulo (un nombre que no escribe, un symlink).
    Los protegidos cuentan dentro de Keep, salvo lo que no es un release del módulo; con los
    lugares que sobran se conservan los más recientes y el resto se borra. Si los protegidos ya
    son más que Keep, se borra todo lo no protegido y ProtectedOverflow lo dice.

    Blocked no vacío = no se borra nada, y dice por qué: el servidor no respondió, 'current' no es
    un symlink del módulo o no apunta exactamente a un release, o no se pudo saber qué está en uso.

    Stale: las carpetas .prune-* de un borrado anterior que ya no corre (se barren); StaleLive, las
    de uno que sigue corriendo (no se tocan).

    Devuelve @{ Keep; Total; Current; Previous; Blocked; Delete (del más viejo al más reciente);
    Retained (del más reciente al más viejo, con Reasons); FreedKB; ProtectedOverflow; Stale;
    StaleKB; StaleLive }.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$List,
        [Parameter(Mandatory)][int]$Keep,
        [Parameter(Mandatory)]$Usage,
        [AllowEmptyCollection()][string[]]$Protect = @()
    )

    $result = [ordered]@{
        Keep              = $Keep
        Total             = 0
        Current           = $List.Current
        Previous          = $List.Previous
        Blocked           = ''
        Delete            = @()
        Retained          = @()
        FreedKB           = [long]0
        ProtectedOverflow = $false
        Stale             = @()
        StaleKB           = [long]0
        StaleLive         = @()
    }
    $prop = { param($n, $default) if ($Usage.PSObject.Properties[$n]) { $Usage.$n } else { $default } }
    $allStale = @(& $prop 'Stale' @())
    $result.Stale = @($allStale | Where-Object { -not $_.Live })
    $result.StaleLive = @($allStale | Where-Object { $_.Live })
    $result.StaleKB = [long](($result.Stale | Measure-Object -Property SizeKB -Sum).Sum)
    if (-not $List.Reachable) {
        $result.Blocked = 'el servidor no respondió al sondeo de releases'
        return [pscustomobject]$result
    }
    $releases = @($List.Releases)
    $result.Total = $releases.Count
    if (-not $List.HasReleases -or $releases.Count -eq 0 -or $Keep -lt 2) { return [pscustomobject]$result }
    if ($List.CurrentState -eq 'notlink') {
        $result.Blocked = "'current' no es un symlink: la app no la publicó el módulo y no se sabe qué release está activo"
        return [pscustomobject]$result
    }
    if ($List.CurrentState -ne 'link') {
        $result.Blocked = "no hay 'current': sin un release activo no se borra ninguno"
        return [pscustomobject]$result
    }
    $currentProblem = & $prop 'CurrentProblem' ''
    if ($currentProblem) {
        $result.Blocked = "'current' no apunta a un release de releases/ (llega a $currentProblem): no se sabe qué release se sirve"
        return [pscustomobject]$result
    }
    if (-not $Usage.Known) {
        $result.Blocked = "no se pudo saber qué releases están en uso ($($Usage.Why))"
        return [pscustomobject]$result
    }

    $sorted = @($releases | Sort-Object -Property @{ Expression = { Get-ReleaseActivity $_ } }, Release -Descending)
    $symlinks = @(& $prop 'Symlinks' @())
    # Sin previous en el historial (no hay, alguien movió 'current' a mano, no se pudo escribir),
    # el destino más probable de un rollback es el más reciente después de current.
    $probable = ''
    if (-not $List.Previous) {
        $probable = @($sorted | Where-Object {
                $_.Release -cne $List.Current -and (Test-ReleaseNameForPrune $_.Release) -and $symlinks -cnotcontains $_.Release
            } | Select-Object -First 1 | ForEach-Object Release)[0]
    }
    $protectedReasons = @{}
    $notModule = @{}
    foreach ($r in $sorted) {
        $why = [System.Collections.Generic.List[string]]::new()
        if (-not (Test-ReleaseNameForPrune $r.Release)) { $why.Add('no es un nombre de release del módulo'); $notModule[$r.Release] = $true }
        if ($symlinks -ccontains $r.Release) { $why.Add('es un symlink, no una carpeta del módulo'); $notModule[$r.Release] = $true }
        if ($r.Release -ceq $List.Current) { $why.Add('current') }
        if ($List.Previous -and $r.Release -ceq $List.Previous) { $why.Add('previous') }
        if ($probable -and $r.Release -ceq $probable) { $why.Add('previous probable: el historial no dice cuál es previous') }
        if (@($Protect) -ccontains $r.Release) { $why.Add('recién desplegado') }
        if ($Usage.InUse.ContainsKey($r.Release)) {
            foreach ($u in $Usage.InUse[$r.Release]) { $why.Add("en uso: $u") }
        }
        if ($why.Count -gt 0) { $protectedReasons[$r.Release] = $why.ToArray() }
    }

    # Lo que no es un release del módulo se conserva sin ocupar un lugar de keep.
    $slots = $Keep - @($protectedReasons.Keys | Where-Object { -not $notModule.ContainsKey($_) }).Count
    $result.ProtectedOverflow = $slots -lt 0
    $retained = [System.Collections.Generic.List[object]]::new()
    $delete = [System.Collections.Generic.List[object]]::new()
    foreach ($r in $sorted) {
        $entry = [pscustomobject]@{
            Release   = $r.Release
            SizeKB    = $r.SizeKB
            ActiveUtc = Get-ReleaseActivity $r
            Reasons   = @()
        }
        if ($protectedReasons.ContainsKey($r.Release)) {
            $entry.Reasons = $protectedReasons[$r.Release]
            $retained.Add($entry)
        } elseif ($slots -gt 0) {
            $slots--
            $entry.Reasons = @("entre los $Keep más recientes")
            $retained.Add($entry)
        } else {
            $delete.Add($entry)
        }
    }
    $delete.Reverse()
    $result.Retained = $retained.ToArray()
    $result.Delete = $delete.ToArray()
    $result.FreedKB = [long](($delete | Measure-Object -Property SizeKB -Sum).Sum)
    return [pscustomobject]$result
}

function Get-ReleaseListAfterDeploy {
    <#
    .SYNOPSIS
    Puro: el listado de releases tal como queda después de desplegar -Release.
    .DESCRIPTION
    Para el plan de un despliegue: el release nuevo pasa a current (y es el más reciente), el que
    era current pasa a previous. Redesplegar el release activo no cambia previous (en el
    historial, X -> X no es un cambio).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$List,
        [Parameter(Mandatory)][string]$Release
    )

    $after = $List.PSObject.Copy()
    if (-not $List.Reachable) { return $after }
    $now = [datetime]::UtcNow
    $existing = @($List.Releases | Where-Object { $_.Release -ceq $Release }) | Select-Object -First 1
    $new = if ($existing) { $existing.PSObject.Copy() } else {
        [pscustomobject]@{
            Release = $Release; DeployedAtUtc = $now; DeployedSource = 'history'; SizeKB = [long]0
            Version = ''; Problem = ''; Dirty = ($Release -match '-dirty$'); Details = @{}; LastActiveUtc = $now
        }
    }
    $new.DeployedAtUtc = $now
    if ($new.PSObject.Properties['LastActiveUtc']) { $new.LastActiveUtc = $now }
    else { $new | Add-Member -NotePropertyName LastActiveUtc -NotePropertyValue $now }

    if ($List.CurrentState -eq 'link' -and $List.Current -cne $Release) { $after.Previous = $List.Current }
    $after.Current = $Release
    $after.CurrentState = 'link'
    $after.HasReleases = $true
    $after.Releases = @($new) + @($List.Releases | Where-Object { $_.Release -cne $Release })
    return $after
}

function Get-ReleasePruneLines {
    <#
    .SYNOPSIS
    Puro: las líneas @{ Text; Level } que muestran lo que la retención borra y lo que conserva.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Selection)

    $out = [System.Collections.Generic.List[object]]::new()
    function Add([string]$Text, [string]$Level = 'info') { $out.Add([pscustomobject]@{ Text = $Text; Level = $Level }) }

    if ($Selection.Blocked) {
        Add "No se borra ningún release: $($Selection.Blocked)." 'warn'
        return $out.ToArray()
    }
    $staleText = Get-ReleaseStaleText $Selection
    if ($staleText) { Add $staleText 'warn' }
    if (@($Selection.Delete).Count -eq 0) {
        Add "Retención (releases.keep: $($Selection.Keep)): hay $($Selection.Total) release(s); no sobra ninguno." 'muted'
        return $out.ToArray()
    }
    Add ("Retención (releases.keep: $($Selection.Keep)): se borran $(@($Selection.Delete).Count) de $($Selection.Total) " +
        "releases y se liberan $(Format-ReleaseSize $Selection.FreedKB):") 'warn'
    foreach ($d in $Selection.Delete) {
        Add "  - $($d.Release)  ($(Format-ReleaseSize $d.SizeKB), en uso por última vez $(Format-ReleaseDate $d.ActiveUtc))" 'warn'
    }
    Add ('Se conservan: ' + (($Selection.Retained | ForEach-Object { "$($_.Release) ($($_.Reasons -join '; '))" }) -join ', '))
    if ($Selection.ProtectedOverflow) {
        Add "Los releases protegidos ya son más que $($Selection.Keep): solo se borran los que no lo están." 'warn'
    }
    return $out.ToArray()
}

function Get-ReleaseStaleText {
    # Las carpetas .prune-* de un borrado anterior, en una frase; vacío si no hay.
    param([Parameter(Mandatory)]$Selection)
    $parts = @()
    if (@($Selection.Stale).Count -gt 0) {
        $parts += ("$(@($Selection.Stale).Count) carpeta(s) de un borrado que no terminó se barren " +
            "($(Format-ReleaseSize $Selection.StaleKB)): $(@($Selection.Stale.Name) -join ', ')")
    }
    if (@($Selection.StaleLive).Count -gt 0) {
        $parts += "se están borrando: $(@($Selection.StaleLive.Name) -join ', ')"
    }
    return ($parts -join '; ')
}

function Test-ReleasePruneWork {
    # Si la selección tiene algo que hacer en el servidor: releases que borrar o carpetas que barrer.
    param([Parameter(Mandatory)]$Selection)
    return (-not $Selection.Blocked -and (@($Selection.Delete).Count -gt 0 -or @($Selection.Stale).Count -gt 0))
}

function Format-ReleaseDate {
    param([datetime]$Utc)
    if ($Utc -eq [datetime]::MinValue) { return '?' }
    return $Utc.ToLocalTime().ToString('yyyy-MM-dd HH:mm')
}

function ConvertTo-ReleasePruneRows {
    <#
    .SYNOPSIS
    Puro: la sección 'Retención' de un plan (ADR 0009): una fila por release que se borra.
    .DESCRIPTION
    Un bloqueo es un aviso en el plan de un despliegue (el despliegue sigue; solo no se borra
    nada) y un error con -BlockedIsError, en -PruneReleases, donde borrar es lo único que se hace.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Selection,
        [switch]$BlockedIsError
    )

    $rows = [ordered]@{}
    $rows['Política'] = "conservar $($Selection.Keep) releases (releases.keep), current incluido"
    if ($Selection.Blocked) {
        $rows['Bloqueo'] = New-DeployPlanRow "no se borra ningún release: $($Selection.Blocked)" $(if ($BlockedIsError) { 'error' } else { 'warn' })
        return $rows
    }
    $staleText = Get-ReleaseStaleText $Selection
    if ($staleText) { $rows['A medio borrar'] = New-DeployPlanRow $staleText 'warn' }
    if (@($Selection.Delete).Count -eq 0) {
        $rows['Se borran'] = New-DeployPlanRow "ninguno: hay $($Selection.Total) release(s)" 'muted'
    } else {
        foreach ($d in $Selection.Delete) {
            $rows["Borrar $($d.Release)"] = New-DeployPlanRow "$(Format-ReleaseSize $d.SizeKB), en uso por última vez $(Format-ReleaseDate $d.ActiveUtc)" 'warn'
        }
        $rows['Se libera'] = "$(Format-ReleaseSize $Selection.FreedKB) en $(@($Selection.Delete).Count) release(s)"
    }
    $rows['Se conservan'] = (($Selection.Retained | ForEach-Object { "$($_.Release) ($($_.Reasons -join '; '))" }) -join ', ')
    if ($Selection.ProtectedOverflow) {
        $rows['Protegidos'] = New-DeployPlanRow "ya son más que $($Selection.Keep): solo se borran los que no lo están" 'warn'
    }
    return $rows
}

function New-ReleasePruneTarget {
    <#
    .SYNOPSIS
    Lo que la retención necesita de la app: dónde está, cómo llegar y qué la hace completa.
    .PARAMETER Kind
    El chequeo de List-Releases.sh (ReleaseCheck-<Kind>.sh): NodeApi para las APIs (Node y Dart),
    StaticWeb para los sitios.
    .PARAMETER Unit
    La unidad de systemd de la app, si la tiene: su WorkingDirectory y ExecStart también protegen.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Cmdlet,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$AppDir,
        [Parameter(Mandatory)][ValidateSet('StaticWeb', 'NodeApi')][string]$Kind,
        [Parameter(Mandatory)]$Ssh,
        [Parameter(Mandatory)][string]$EnvFile,
        [hashtable]$CheckPlaceholders = @{},
        [bool]$UseSudo = $false,
        [string]$Unit = ''
    )
    return [pscustomobject]@{
        Cmdlet = $Cmdlet; Name = $Name; Server = $Server; AppDir = $AppDir; Kind = $Kind
        CheckPlaceholders = $CheckPlaceholders; UseSudo = $UseSudo; Unit = $Unit; EnvFile = $EnvFile; Ssh = $Ssh
    }
}

function New-StaticWebPruneTarget {
    # La app de Publish-StaticWeb: /var/www/<name>, completa con index.html y macss-release.json.
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Server, [Parameter(Mandatory)]$Ssh,
          [Parameter(Mandatory)][string]$EnvFile)
    return New-ReleasePruneTarget -Cmdlet 'Publish-StaticWeb' -Name $Config.Name -Server $Server `
        -AppDir "/var/www/$($Config.Name)" -Kind 'StaticWeb' -Ssh $Ssh -EnvFile $EnvFile `
        -CheckPlaceholders @{ '__MANIFEST__' = $script:StaticWebManifestName }
}

function New-ApiPruneTarget {
    <#
    .SYNOPSIS
    La app de Publish-NodeApi o Publish-DartApi: /opt/app/<name>, completa con RELEASE y el
    ejecutable (ReleaseCheck-NodeApi.sh; para Dart, bin/server).
    .DESCRIPTION
    Con systemd, la unidad de la app se llama como la app: su WorkingDirectory y ExecStart
    también protegen. Con runtime.useSudo, el borrado va con sudo.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('Publish-NodeApi', 'Publish-DartApi')][string]$Cmdlet,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Entrypoint,
        [Parameter(Mandatory)][string]$ProcessManager,
        [bool]$UseSudo = $false,
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)]$Ssh,
        [Parameter(Mandatory)][string]$EnvFile
    )
    return New-ReleasePruneTarget -Cmdlet $Cmdlet -Name $Name -Server $Server -AppDir "/opt/app/$Name" `
        -Kind 'NodeApi' -Ssh $Ssh -EnvFile $EnvFile -CheckPlaceholders @{ '__ENTRYPOINT__' = $Entrypoint } `
        -UseSudo $UseSudo -Unit $(if ($ProcessManager -eq 'systemd') { $Name } else { '' })
}

function Add-ReleasePrunePlanSection {
    <#
    .SYNOPSIS
    Agrega al plan de un despliegue (New-DeployPlan) lo que borrará la retención después.
    .DESCRIPTION
    Sin releases.keep no agrega nada. Simula el estado después del despliegue; un bloqueo o un
    sondeo que falla son avisos, no errores: no impiden desplegar, solo que se borre.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Plan,
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][int]$Keep,
        [Parameter(Mandatory)][string]$Release
    )

    if ($Keep -lt 2) { return }
    try {
        $probe = Get-ReleasePruneProbe -Target $Target
        $after = Get-ReleaseListAfterDeploy -List $probe.List -Release $Release
        $sel = Select-ReleasesToPrune -List $after -Keep $Keep -Usage (Get-ReleaseUsageAfterDeploy $probe.Usage) -Protect @($Release)
        $rows = ConvertTo-ReleasePruneRows -Selection $sel
        if (-not $sel.Blocked -and @($sel.Delete).Count -gt 0) {
            $Plan.Actions = @($Plan.Actions) + ("Después de verificar, borrar $(@($sel.Delete).Count) release(s) viejo(s) " +
                "(releases.keep: $Keep): $(@($sel.Delete.Release) -join ', ')")
        }
    } catch {
        $rows = [ordered]@{
            'Política' = "conservar $Keep releases (releases.keep), current incluido"
            'Sondeo'   = New-DeployPlanRow "no se pudo saber qué releases sobran: $($_.Exception.Message)" 'warn'
        }
    }
    $Plan.Sections['Retención de releases'] = $rows
}

function Get-ReleaseUsageAfterDeploy {
    <#
    .SYNOPSIS
    Puro: el uso tal como queda después de desplegar, para el plan.
    .DESCRIPTION
    El despliegue vuelve a apuntar 'current' a releases/<release nuevo>: un 'current' que hoy no
    apunta exactamente a un release no bloquea el plan. El release que hoy sirve sigue protegido
    (INUSE), y la retención real vuelve a sondear después del despliegue.
    #>
    param([Parameter(Mandatory)]$Usage)
    $u = $Usage.PSObject.Copy()
    if ($u.PSObject.Properties['CurrentProblem']) { $u.CurrentProblem = '' }
    return $u
}

function Get-ReleaseSshArgs([Parameter(Mandatory)]$Target) {
    return @{ User = $Target.Ssh.User; IP = $Target.Ssh.HostName; Port = [int]$Target.Ssh.Port; KeyPath = $Target.Ssh.IdentityFile }
}

function Get-ReleasePruneProbe {
    <#
    .SYNOPSIS
    El sondeo de la retención: List-Releases.sh con el uso de cada release (__USAGE__=1).
    .DESCRIPTION
    Devuelve @{ List; Usage; Lines }. Solo lee: no toma el bloqueo ni cambia nada.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Target)

    $placeholders = @{ '__APP_DIR__' = $Target.AppDir; '__USAGE__' = '1'; '__UNIT__' = "$($Target.Unit)" } + $Target.CheckPlaceholders
    $script = Get-ReleaseScript -ScriptName 'List-Releases.sh' -Kind $Target.Kind -Placeholders $placeholders
    $sshArgs = Get-ReleaseSshArgs $Target
    $lines = @(Invoke-RemoteScriptCapture -ScriptContent $script @sshArgs -ScriptPrefix 'psdevops_prune_probe_')
    return [pscustomobject]@{
        List  = ConvertFrom-ReleaseListOutput -Lines $lines
        Usage = ConvertFrom-ReleaseUsageOutput -Lines $lines
        Lines = $lines
    }
}

function Invoke-ReleasePruneScript {
    <#
    .SYNOPSIS
    Corre Prune-Releases.sh: borra los releases de la selección, bajo el bloqueo de la app.
    .DESCRIPTION
    Devuelve @{ ExitCode; Pruned; Swept; FreedKB; Kept (release -> motivo); Gone; Failed
    (release -> motivo); Lines }. No lanza por el código de salida: cada llamador decide si es un
    error. El script no mide lo que borra: FreedKB sale de -SizesKB (el sondeo).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Releases,
        [hashtable]$SizesKB = @{},
        [Parameter(Mandatory)][string]$ExpectedCurrent,
        [AllowEmptyCollection()][string[]]$Protect = @()
    )

    $Releases = @($Releases | Where-Object { $_ })
    foreach ($n in $Releases) {
        if (-not (Test-ReleaseNameForPrune $n)) { throw "Nombre de release no válido para la retención: '$n'." }
    }
    foreach ($n in @($Protect) + $ExpectedCurrent) {
        if (-not (Test-ReleaseNameSafe $n)) { throw "Nombre de release no válido para la retención: '$n'." }
    }
    $placeholders = @{
        '__APP_DIR__'          = $Target.AppDir
        '__RELEASES__'         = (@($Releases) -join ' ')
        '__EXPECTED_CURRENT__' = $ExpectedCurrent
        '__PROTECT__'          = (@($Protect) -join ' ')
        '__UNIT__'             = "$($Target.Unit)"
        '__ACTOR__'            = (Get-MacssActor)
        '__USE_SUDO__'         = $(if ($Target.UseSudo) { '1' } else { '0' })
    }
    $script = Get-ReleaseScript -ScriptName 'Prune-Releases.sh' -Placeholders $placeholders
    $sshArgs = Get-ReleaseSshArgs $Target
    $r = Invoke-RemoteScriptCapture -ScriptContent $script @sshArgs -ScriptPrefix 'psdevops_prune_' -WithExitCode

    $pruned = [System.Collections.Generic.List[string]]::new()
    $swept = [System.Collections.Generic.List[string]]::new()
    $gone = [System.Collections.Generic.List[string]]::new()
    $kept = [ordered]@{}
    $failed = [ordered]@{}
    $freed = [long]0
    foreach ($line in @($r.Lines)) {
        $l = "$line".TrimEnd("`r")
        if ($l -match '^PRUNED:([^\t]+)\t?(\d*)') {
            $pruned.Add($Matches[1])
            if ($Matches[2]) { $freed += [long]$Matches[2] } elseif ($SizesKB.ContainsKey($Matches[1])) { $freed += [long]$SizesKB[$Matches[1]] }
        }
        elseif ($l -match '^SWEPT:(.+)$') {
            $swept.Add($Matches[1])
            if ($SizesKB.ContainsKey($Matches[1])) { $freed += [long]$SizesKB[$Matches[1]] }
        }
        elseif ($l -match '^KEPT:([^\t]+)\t?(.*)$') { $kept[$Matches[1]] = $Matches[2] }
        elseif ($l -match '^GONE:(.+)$') { $gone.Add($Matches[1]) }
        elseif ($l -match '^FAILED:([^\t]+)\t?(.*)$') { $failed[$Matches[1]] = $Matches[2] }
    }
    return [pscustomobject]@{
        ExitCode = [int]$r.ExitCode
        Pruned   = $pruned.ToArray()
        Swept    = $swept.ToArray()
        FreedKB  = $freed
        Kept     = $kept
        Gone     = $gone.ToArray()
        Failed   = $failed
        Lines    = @($r.Lines)
    }
}

function Get-ReleasePruneFailure {
    # El problema de una retención que no terminó bien, en una frase; vacío si terminó bien.
    param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)]$Target)
    switch ($Result.ExitCode) {
        0 { return '' }
        75 { return "otra operación (despliegue, rollback o retención) está en curso en $($Target.AppDir): espere a que termine y repita" }
        3 { return "'current' cambió desde el sondeo (otra operación cambió la app): no se borró nada" }
        4 { return "'current' no apunta a un release de releases/ (una cadena de symlinks o una subcarpeta): no se borró nada" }
        6 { return "no se pudo saber qué releases están en uso: no se borró nada ($((@($Result.Lines) | Select-Object -Last 1)))" }
        5 {
            $f = @($Result.Failed.Keys | ForEach-Object { "$_ ($($Result.Failed[$_]))" }) -join ', '
            return "no se pudo borrar: $f"
        }
        255 { return "ssh no pudo conectar con '$($Target.Server)' o se cortó: $((@($Result.Lines) | Select-Object -Last 3) -join ' ')" }
        default { return "el script de retención salió con código $($Result.ExitCode): $((@($Result.Lines) | Select-Object -Last 3) -join ' ')" }
    }
}

function Write-ReleasePruneResult {
    param([Parameter(Mandatory)]$Result)
    foreach ($p in $Result.Pruned) { Write-Host "    borrado: $p" -ForegroundColor DarkGray }
    foreach ($k in $Result.Kept.Keys) { Write-Host "    se conservó $k ($($Result.Kept[$k]))" -ForegroundColor Yellow }
    foreach ($g in $Result.Gone) { Write-Host "    $g ya no existía" -ForegroundColor DarkGray }
    foreach ($w in @($Result.Swept)) { Write-Host "    barrida: $w (de un borrado que no terminó)" -ForegroundColor DarkGray }
}

function Get-ReleasePruneSizes {
    # Lo que mide el sondeo de cada release y carpeta que se borra: el script no vuelve a medir.
    param([Parameter(Mandatory)]$Selection)
    $sizes = @{}
    foreach ($d in @($Selection.Delete)) { $sizes[$d.Release] = [long]$d.SizeKB }
    foreach ($t in @($Selection.Stale)) { $sizes[$t.Name] = [long]$t.SizeKB }
    return $sizes
}

function Get-ReleasePruneRetryHint {
    param([Parameter(Mandatory)]$Target)
    return "$($Target.Cmdlet) -EnvFile $(Format-PowerShellArgument $Target.EnvFile) -PruneReleases"
}

function Invoke-PostDeployPrune {
    <#
    .SYNOPSIS
    La retención después de un despliegue que verificó: borra los releases que sobran.
    .DESCRIPTION
    Sin releases.keep (Keep 0) no hace nada: ni siquiera se conecta. Con Keep, sondea (con su
    propio ssh), elige con Select-ReleasesToPrune protegiendo el release recién desplegado y
    borra con Prune-Releases.sh, que toma el bloqueo de la app.

    Nunca lanza: el despliegue ya terminó y verificó. Cualquier problema (el bloqueo, permisos,
    ssh, 'current' que ya no es el release desplegado) es un aviso con el comando para repetir la
    retención.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][int]$Keep,
        [Parameter(Mandatory)][string]$Release
    )

    if ($Keep -lt 2) { return $null }
    $hint = Get-ReleasePruneRetryHint $Target
    try {
        Write-Host ""
        Write-Host "  Retención de releases (releases.keep: $Keep)..." -ForegroundColor Cyan
        $probe = Get-ReleasePruneProbe -Target $Target
        if ($probe.List.Reachable -and $probe.List.CurrentState -eq 'link' -and $probe.List.Current -cne $Release) {
            Write-Warning ("La retención no borró nada: 'current' es $($probe.List.Current), no el release desplegado ($Release); " +
                "otra operación cambió la app. Revise y repita: $hint")
            return $null
        }
        $sel = Select-ReleasesToPrune -List $probe.List -Keep $Keep -Usage $probe.Usage -Protect @($Release)
        if ($sel.Blocked) {
            Write-Warning "La retención no borró nada: $($sel.Blocked). Revise y repita: $hint"
            return $null
        }
        if (-not (Test-ReleasePruneWork $sel)) {
            Write-Host "  Hay $($sel.Total) release(s); no sobra ninguno." -ForegroundColor DarkGray
            return [pscustomobject]@{ Pruned = @(); Swept = @(); FreedKB = [long]0; Selection = $sel }
        }
        $r = Invoke-ReleasePruneScript -Target $Target -Releases @($sel.Delete | ForEach-Object Release) -ExpectedCurrent $Release -Protect @($Release) `
            -SizesKB (Get-ReleasePruneSizes $sel)
        Write-ReleasePruneResult $r
        $problem = Get-ReleasePruneFailure -Result $r -Target $Target
        if ($problem) {
            Write-Warning "El despliegue terminó bien, pero la retención de releases no: $problem. Para repetirla: $hint"
        } else {
            Write-Host "  Se borraron $(@($r.Pruned).Count) release(s); se liberaron $(Format-ReleaseSize $r.FreedKB)." -ForegroundColor Green
        }
        return [pscustomobject]@{ Pruned = @($r.Pruned); Swept = @($r.Swept); FreedKB = $r.FreedKB; Selection = $sel }
    } catch {
        Write-Warning "El despliegue terminó bien, pero la retención de releases falló: $($_.Exception.Message). Para repetirla: $hint"
        return $null
    }
}

function Show-ReleasePrunePreview {
    <#
    .SYNOPSIS
    Para -Plan de un despliegue: qué borraría la retención después de desplegar -Release.
    .DESCRIPTION
    Sondea el servidor, simula el estado después del despliegue (Get-ReleaseListAfterDeploy) y
    muestra la selección. Es la misma que hará -Apply si el servidor no cambia entre tanto. Nunca
    lanza: un sondeo que falla es un aviso en el plan.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][int]$Keep,
        [Parameter(Mandatory)][string]$Release
    )

    Write-Host ""
    Write-Host "  --- Retención de releases ---" -ForegroundColor Cyan
    try {
        $probe = Get-ReleasePruneProbe -Target $Target
        $after = Get-ReleaseListAfterDeploy -List $probe.List -Release $Release
        $sel = Select-ReleasesToPrune -List $after -Keep $Keep -Usage (Get-ReleaseUsageAfterDeploy $probe.Usage) -Protect @($Release)
        foreach ($l in (Get-ReleasePruneLines -Selection $sel)) {
            $color = switch ($l.Level) { 'ok' { 'Green' } 'warn' { 'Yellow' } 'error' { 'Red' } 'muted' { 'DarkGray' } default { 'White' } }
            Write-Host "  $($l.Text)" -ForegroundColor $color
        }
        Write-Host "  Solo después de un despliegue que verificó; si falla, no se borra nada." -ForegroundColor DarkGray
        return $sel
    } catch {
        Write-Host "  No se pudo sondear qué releases sobran: $($_.Exception.Message)" -ForegroundColor Yellow
        return $null
    }
}

function Invoke-ReleasePruneCommand {
    <#
    .SYNOPSIS
    -PruneReleases de un cmdlet: la retención sin desplegar (plan, o -Apply para borrar).
    .DESCRIPTION
    Las mismas reglas que después de un despliegue (Select-ReleasesToPrune) y el mismo bloqueo.
    No compila, no sube nada, no mira el árbol git ni reinicia procesos. Sin -Apply solo muestra
    el plan y guarda el reporte. Con -Apply muestra el mismo plan, pide confirmación y borra; a
    diferencia de la retención después de un despliegue, aquí un problema es un error.
    .PARAMETER KeepFromParameter
    Keep vino de -Keep y no de publish.yaml: el comando sugerido lo repite.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('PrunePlan', 'PruneApply')][string]$Mode,
        [Parameter(Mandatory)]$Target,
        [Parameter(Mandatory)][int]$Keep,
        [Parameter(Mandatory)][string]$ProjectRoot,
        [switch]$KeepFromParameter,
        [switch]$AutoApprove
    )

    if ($Keep -lt 2) {
        throw ("$($Target.Cmdlet) -PruneReleases necesita cuántos releases conservar: declare releases.keep en publish.yaml " +
            "(por ejemplo 'releases:' y debajo 'keep: 5'; mínimo 2) o indíquelo con -Keep <n>.")
    }

    $probe = Get-ReleasePruneProbe -Target $Target
    $sel = Select-ReleasesToPrune -List $probe.List -Keep $Keep -Usage $probe.Usage
    $actions = @()
    if (Test-ReleasePruneWork $sel) {
        $actions += "Tomar el bloqueo de $($Target.AppDir) y volver a comprobar current, previous y qué está en uso"
        if (@($sel.Delete).Count -gt 0) {
            $actions += "Apartar $(@($sel.Delete).Count) release(s) de $($Target.AppDir)/releases: $(@($sel.Delete.Release) -join ', ')"
        }
        if (@($sel.Stale).Count -gt 0) {
            $actions += "Barrer $(@($sel.Stale).Count) carpeta(s) de un borrado que no terminó: $(@($sel.Stale.Name) -join ', ')"
        }
        $actions += "Registrar cada borrado en $($Target.AppDir)/.macss/prune.log y soltar el bloqueo"
        $actions += 'Borrar lo apartado (sin el bloqueo: un despliegue o un rollback pueden correr mientras tanto)'
    }
    $plan = New-DeployPlan -Cmdlet $Target.Cmdlet -Target "$($Target.Server) ($($Target.Ssh.HostName))" `
        -Sections ([ordered]@{ 'Retención de releases' = (ConvertTo-ReleasePruneRows -Selection $sel -BlockedIsError) }) `
        -Actions $actions
    $keepArg = if ($KeepFromParameter) { " -Keep $Keep" } else { '' }

    if ($Mode -eq 'PrunePlan') {
        Write-Host "  Modo: SOLO REPORTE (no se realizarán cambios)" -ForegroundColor Yellow
        Show-DeployPlan -Plan $plan
        if (Test-ReleasePruneWork $sel) {
            Write-Host "  Para hacerlo: $(Get-ReleasePruneRetryHint $Target)$keepArg -Apply" -ForegroundColor Cyan
        }
        $reportPath = Save-DeployPlan -Plan $plan -ProjectRoot $ProjectRoot
        Write-Host "  Reporte del plan: $reportPath" -ForegroundColor DarkGray
        Write-Host ""
        return [pscustomobject]@{ Plan = $plan; Prune = $sel; ReportPath = $reportPath }
    }

    Show-DeployPlan -Plan $plan
    $blockers = @(Get-DeployPlanBlocker -Plan $plan)
    if ($blockers.Count -gt 0) {
        throw ("No se puede aplicar la retención: $($blockers.Count) problema(s):`n  - " + ($blockers -join "`n  - "))
    }
    if (-not (Test-ReleasePruneWork $sel)) {
        Write-Host "  No sobra ningún release: no hay nada que borrar." -ForegroundColor Green
        Write-Host ""
        return [pscustomobject]@{ Pruned = @(); Swept = @(); FreedKB = [long]0; Prune = $sel }
    }
    $what = ("Borrar $(@($sel.Delete).Count) release(s) y $(@($sel.Stale).Count) carpeta(s) a medio borrar de $($Target.Name) " +
        "en '$($Target.Server)' ($(Format-ReleaseSize ($sel.FreedKB + $sel.StaleKB)))")
    if (-not (Confirm-MacssChange -Action $what -AutoApprove:$AutoApprove)) {
        Write-Host "  Retención cancelada." -ForegroundColor Yellow
        return
    }

    $r = Invoke-ReleasePruneScript -Target $Target -Releases @($sel.Delete | ForEach-Object Release) -ExpectedCurrent $sel.Current `
        -SizesKB (Get-ReleasePruneSizes $sel)
    Write-ReleasePruneResult $r
    $problem = Get-ReleasePruneFailure -Result $r -Target $Target
    if ($problem) {
        $done = if (@($r.Pruned).Count -gt 0) { " Se borraron $(@($r.Pruned).Count): $(@($r.Pruned) -join ', ')." } else { '' }
        throw "La retención de releases no terminó: $problem.$done"
    }
    Write-Host ""
    Write-Host "  Se borraron $(@($r.Pruned).Count) release(s); se liberaron $(Format-ReleaseSize $r.FreedKB)." -ForegroundColor Green
    Write-Host ""
    return [pscustomobject]@{ Pruned = @($r.Pruned); Swept = @($r.Swept); FreedKB = $r.FreedKB; Prune = $sel }
}

function Get-PublishRetention {
    <#
    .SYNOPSIS
    releases.keep del publish.yaml de la carpeta, o 0 si no hay publish.yaml o no lo declara.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][string]$ProjectRoot)

    $resolution = Resolve-PublishConfigPath -ProjectRoot $ProjectRoot
    if (-not $resolution.Path) { return 0 }
    return Resolve-ReleaseRetention -PublishConfig (Get-Content $resolution.Path -Raw | ConvertFrom-Yaml)
}

function Invoke-ApiPruneCommand {
    <#
    .SYNOPSIS
    -PruneReleases de Publish-NodeApi y Publish-DartApi: lee la app, arma el destino y delega en
    Invoke-ReleasePruneCommand.
    .DESCRIPTION
    Lee lo mismo que -Apply (nombre, entrypoint, process manager, useSudo) sin mirar el árbol git
    ni el env file más allá del destino.
    .PARAMETER Keep
    El -Keep del cmdlet; 0 = el releases.keep de publish.yaml.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Publish-NodeApi', 'Publish-DartApi')][string]$Cmdlet,
        [Parameter(Mandatory)][ValidateSet('PrunePlan', 'PruneApply')][string]$Mode,
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$EnvFile,
        [int]$Keep = 0,
        [switch]$AutoApprove
    )

    if ($Cmdlet -eq 'Publish-NodeApi') {
        $cfg = Resolve-NodeApiReleaseConfig -ProjectRoot $ProjectRoot
        $entry = $cfg.Entrypoint
    } else {
        $publishYamlPath = Join-Path $ProjectRoot 'publish.yaml'
        $pubspecPath = Join-Path $ProjectRoot 'pubspec.yaml'
        if (-not (Test-Path $publishYamlPath)) { throw "No se encontró publish.yaml. Ejecute 'Publish-DartApi -Init' primero." }
        if (-not (Test-Path $pubspecPath)) { throw "No se encontró pubspec.yaml en $ProjectRoot." }
        $cfg = Resolve-DartApiConfig -PublishConfig (Get-Content $publishYamlPath -Raw | ConvertFrom-Yaml) `
            -Pubspec (Read-DartPubspec -Path $pubspecPath)
        $entry = 'bin/server'
    }
    $retention = if ($Keep -ge 2) { $Keep } else { Get-PublishRetention -ProjectRoot $ProjectRoot }
    $server = Resolve-DeployTargetFromEnv -ProjectRoot $ProjectRoot -EnvFile $EnvFile -Cmdlet $Cmdlet
    $target = New-ApiPruneTarget -Cmdlet $Cmdlet -Name $cfg.Name -Entrypoint $entry -ProcessManager $cfg.ProcessManager `
        -UseSudo ([bool]$cfg.UseSudo) -Server $server -EnvFile $EnvFile -Ssh (Read-SSHConfig -HostAlias $server)
    $result = Invoke-ReleasePruneCommand -Mode $Mode -Target $target -Keep $retention -ProjectRoot $ProjectRoot `
        -KeepFromParameter:($Keep -ge 2) -AutoApprove:$AutoApprove
    if ($Mode -eq 'PruneApply') { return $result }
}
