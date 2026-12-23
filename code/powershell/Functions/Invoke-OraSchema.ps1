function Invoke-OraSchema {
    <#
    .SYNOPSIS
        Despliegue declarativo de un esquema de Oracle con -Init, -Plan y -Apply.

    .DESCRIPTION
        El repositorio contiene el estado deseado del esquema (tablas, secuencias, vistas,
        paquetes, procedimientos, funciones, triggers, tipos y sinónimos privados), un objeto
        por archivo. El cmdlet lo compara con el diccionario del servidor, muestra el plan y
        lo aplica. Sirve desde Oracle 11.2.

            Invoke-OraSchema -Init
            Invoke-OraSchema -Plan  [-Schema <nombre>] [-EnvFile <ruta>]
            Invoke-OraSchema -Apply [-Schema <nombre>] [-EnvFile <ruta>] [-AutoApprove]

        Se ejecuta desde la carpeta de la base (code/db), donde está oraschema.yaml.

        Qué compara y cómo lo aplica:
          código     el texto del archivo contra la fuente del servidor; si difiere, se
                     reemplaza el objeto completo con su CREATE OR REPLACE
          tablas     columnas, constraints, índices y llaves foráneas contra el diccionario;
                     genera ALTER TABLE para lo que se agrega o se modifica
          lo ausente un objeto que está en el servidor y no en el repositorio se informa;
                     nunca se borra

        Las diferencias que no resuelve solo (la definición de un índice o de un constraint
        que cambió) se listan e impiden aplicar hasta resolverlas con un script manual.
        Los pasos de riesgo se listan y no se bloquean: el control es la revisión del plan.

        Frontera del DBA: no gestiona usuarios, roles, permisos, sinónimos públicos,
        database links, jobs ni almacenamiento (ADR 0013).

        No usa DBMS_METADATA_DIFF, cuyo uso exige la licencia del Change Management Pack
        de Oracle: la comparación es propia (ADR 0025).

    .PARAMETER Init
        Crea oraschema.yaml y .env.example en la carpeta actual. No toca la red.

    .PARAMETER Plan
        Muestra qué cambiaría, sin modificar nada. Es el modo por omisión.

    .PARAMETER Apply
        Muestra el plan, pide confirmación, lo aplica y verifica: un plan nuevo debe salir
        vacío y ningún objeto que era válido puede quedar inválido.

    .PARAMETER Schema
        Limita la operación a un esquema de oraschema.yaml.

    .PARAMETER EnvFile
        Env file del ambiente: a qué instancia se despliega y con quién. Por omisión .env

    .PARAMETER AutoApprove
        Aplica sin pedir confirmación. Para CI.

    .NOTES
        Requiere PowerShell 7.4 o superior. El driver de Oracle (ODP.NET administrado) se
        descarga la primera vez, verificado por hash.
        Version: 1.0.0
    #>
    [CmdletBinding(DefaultParameterSetName = 'Plan')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Init')]
        [switch]$Init,

        # No es obligatorio: Plan es el modo por omisión y no modifica nada.
        [Parameter(ParameterSetName = 'Plan')]
        [switch]$Plan,

        [Parameter(Mandatory, ParameterSetName = 'Apply')]
        [switch]$Apply,

        [Parameter(ParameterSetName = 'Plan')]
        [Parameter(ParameterSetName = 'Apply')]
        [string]$Schema,

        [Parameter(ParameterSetName = 'Plan')]
        [Parameter(ParameterSetName = 'Apply')]
        [string]$EnvFile = '.env',

        [Parameter(ParameterSetName = 'Apply')]
        [switch]$AutoApprove
    )

    $ErrorActionPreference = 'Stop'
    Show-MacssBanner -Title 'Invoke-OraSchema'

    if ($Init) {
        Copy-MacssScaffold -Cmdlet 'Invoke-OraSchema' -Files 'oraschema.yaml', '.env.example'
        Write-Host ''
        Write-Host '  Siguiente paso: complete oraschema.yaml, copie .env.example a .env y ejecute Invoke-OraSchema -Plan.' -ForegroundColor Cyan
        return
    }

    $config = Read-OraSchemaConfig
    if (-not (Test-Path -LiteralPath $EnvFile)) {
        throw "No se encontró '$EnvFile'. El env file dice a qué instancia se despliega; vea .env.example."
    }
    $target = Resolve-OraSchemaTarget -EnvVars (Read-DotEnv -Path $EnvFile).Env -EnvFile $EnvFile

    $schemas = @($config.schemas)
    if ($Schema) {
        $schemas = @($schemas | Where-Object { $_.name -eq $Schema.ToUpperInvariant() })
        if ($schemas.Count -eq 0) {
            throw "El esquema '$Schema' no está en oraschema.yaml. Disponibles: $(@($config.schemas.name) -join ', ')"
        }
    }

    # Por el valor del interruptor y no por el conjunto de parámetros: -Apply:$false no aplica.
    $mode = if ($Apply) { 'Apply' } else { 'Plan' }
    Write-Host "  Destino:  $($target.Label)  (desde '$EnvFile')" -ForegroundColor Cyan
    Write-Host "  Usuario:  $($target.User)" -ForegroundColor Cyan
    Write-Host "  Esquemas: $($schemas.name -join ', ')" -ForegroundColor Cyan
    Write-Host "  Modo:     $($mode.ToUpper())" -ForegroundColor $(if ($mode -eq 'Plan') { 'Cyan' } else { 'Yellow' })
    Write-Host ''

    # Primero el repositorio: un archivo que no se entiende se corrige sin haber tocado la red.
    $desired = @{}
    foreach ($s in $schemas) {
        $desired[$s.name] = Read-OraSchemaRepo -Path $s.path -Schema $s.name
        if ($desired[$s.name].Problems.Count -gt 0) {
            $desired[$s.name].Problems | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
            throw "El esquema '$($s.name)' tiene $($desired[$s.name].Problems.Count) archivo(s) o sentencia(s) que no se interpretan. No se comparó nada."
        }
    }

    Initialize-OraSchemaDriver
    $cn = Open-OraSchemaConnection -Target $target -LockTimeout ([int]$config.lock_timeout)
    try {
        Write-Host "  Oracle:   $($cn.ServerVersion)" -ForegroundColor Cyan
        Write-Host ''

        # El plan de un esquema: la comparación, más qué borrados perderían datos.
        $keepExtra = -not $config.drop_objects_not_in_source
        $planOf = {
            param($name, $actual)
            $plan = Compare-OraSchemaModel -Desired $desired[$name] -Actual $actual -Schema $name -KeepExtra:$keepExtra
            $plan.DataLoss = Get-OraSchemaDataLoss -Connection $cn -Schema $name -Steps $plan.Steps
            $plan.BlockDataLoss = [bool]$config.block_on_data_loss
            $plan
        }

        # Se planifican todos antes de tocar el primero.
        $plans = [ordered]@{}
        $invalid = @{}
        $prints = @{}
        foreach ($s in $schemas) {
            Write-Host "  ─── $($s.name) ───" -ForegroundColor Magenta
            $prints[$s.name] = Get-OraSchemaFingerprint -Connection $cn -Schema $s.name
            $actual = Read-OraSchemaCatalog -Connection $cn -Schema $s.name
            $invalid[$s.name] = $actual.Invalid
            $plans[$s.name] = & $planOf $s.name $actual
            Show-OraSchemaPlan -Plan $plans[$s.name]
            if ($plans[$s.name].Steps.Count -eq 0 -and $plans[$s.name].Manual.Count -eq 0) {
                Write-Host '  Sin cambios.' -ForegroundColor Green
            }
            Write-Host ''
        }

        $pending = @($schemas | Where-Object { $plans[$_.name].Steps.Count -gt 0 })
        $manual  = @($schemas | Where-Object { $plans[$_.name].Manual.Count -gt 0 })
        if ($pending.Count -eq 0 -and $manual.Count -eq 0) {
            Write-Host '  Sin cambios: la base ya coincide con el repositorio.' -ForegroundColor Green
            return
        }
        $loss = @($schemas | Where-Object { $plans[$_.name].DataLoss.Count -gt 0 })
        if ($pending.Count -gt 0) { Write-Host "  Con cambios: $($pending.name -join ', ')" -ForegroundColor Yellow }
        if ($mode -eq 'Plan') {
            if ($manual.Count -gt 0) { Write-Host "  Con diferencias que requieren un script manual: $($manual.name -join ', ')" -ForegroundColor Red }
            if ($loss.Count -gt 0) { Write-Host "  Con pérdida de datos: $($loss.name -join ', ')" -ForegroundColor Red }
            return
        }

        # Aplicar dejando diferencias sin resolver rompería la promesa: la base no quedaría
        # igual al repositorio. Se detiene antes de tocar nada.
        if ($manual.Count -gt 0) {
            throw "Hay diferencias que requieren un script manual en: $($manual.name -join ', '). Resuélvalas (o ajuste el archivo a lo que hay en el servidor) y repita. No se aplicó nada."
        }

        # Borrar una tabla con filas o una columna con valores no tiene vuelta atrás.
        if ($config.block_on_data_loss -and $loss.Count -gt 0) {
            throw "El plan borra tablas o columnas con datos en: $($loss.name -join ', '). No se aplicó nada. Mueva o borre antes esos datos, vuelva a declarar el objeto en el repositorio, o ponga 'block_on_data_loss: false' en oraschema.yaml si la pérdida es intencional."
        }

        if (-not (Confirm-MacssChange -Action "Aplicar a '$($target.Label)': $($pending.name -join ', ')" -AutoApprove:$AutoApprove)) {
            Write-Host '  Cancelado.' -ForegroundColor Yellow
            return
        }
        Write-Host ''

        $done = @()
        foreach ($s in $pending) {
            $doneText = if ($done.Count) { $done -join ', ' } else { 'ninguno' }
            # Se aplica el plan que se mostró. Si el esquema tuvo actividad mientras tanto (otro
            # DDL, una recompilación, un permiso), el plan se recalcula: solo vale si sale igual.
            if ((Get-OraSchemaFingerprint -Connection $cn -Schema $s.name) -ne $prints[$s.name]) {
                $again = & $planOf $s.name (Read-OraSchemaCatalog -Connection $cn -Schema $s.name)
                $shown = @($plans[$s.name].Steps | ForEach-Object { $_.Sql }) + @($plans[$s.name].Manual) + @($plans[$s.name].DataLoss)
                $now = @($again.Steps | ForEach-Object { $_.Sql }) + @($again.Manual) + @($again.DataLoss)
                if (($shown -join "`n;`n") -cne ($now -join "`n;`n")) {
                    throw "El esquema '$($s.name)' cambió en '$($target.Label)' después de mostrarse su plan: no se le aplicó nada. Esquemas ya aplicados: $doneText. Repita la orden para ver y aplicar el plan actual."
                }
            }
            Write-Host "  ─── aplicando $($s.name) ───" -ForegroundColor Magenta
            try { Invoke-OraSchemaPlan -Connection $cn -Schema $s.name -Steps $plans[$s.name].Steps }
            catch { throw "$($_.Exception.Message)`nEsquemas ya aplicados: $doneText." }
            $done += $s.name
            Write-Host ''
        }

        # Verificación: lo que era válido sigue válido y un plan nuevo sale vacío.
        $problems = @()
        foreach ($s in $pending) {
            $problems += @(Test-OraSchemaPostApply -Connection $cn -Schema $s.name -InvalidBefore $invalid[$s.name] -Steps $plans[$s.name].Steps)
            $after = Compare-OraSchemaModel -Desired $desired[$s.name] -Actual (Read-OraSchemaCatalog -Connection $cn -Schema $s.name) -Schema $s.name -KeepExtra:$keepExtra
            if ($after.Steps.Count -gt 0 -or $after.Manual.Count -gt 0) {
                $problems += "El esquema '$($s.name)' sigue con $($after.Steps.Count + $after.Manual.Count) diferencia(s) después de aplicar; la primera: $(@($after.Steps | ForEach-Object { "$($_.Action) $($_.Kind.ToLowerInvariant()) $($_.Name)" }) + @($after.Manual) | Select-Object -First 1)"
            }
        }
        if ($problems.Count -gt 0) {
            $problems | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
            throw "Se aplicó, pero la verificación encontró $($problems.Count) problema(s)."
        }
        Write-Host "  Aplicado y verificado: $($done -join ', ')" -ForegroundColor Green
    }
    finally {
        $cn.Dispose()
        Write-Host ''
    }
}
