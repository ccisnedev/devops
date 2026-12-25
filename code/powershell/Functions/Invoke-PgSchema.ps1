function Invoke-PgSchema {
    <#
    .SYNOPSIS
        Despliegue declarativo de esquemas PostgreSQL con pgschema.

    .DESCRIPTION
        Lleva la base al estado que declaran los archivos del repositorio. Se ejecuta
        desde la carpeta de la base (code/db), donde vive pgschema.yaml, y hace lo mismo
        a mano y en CI: lo único que cambia entre ambientes es el env file.

            Invoke-PgSchema -Init
            Invoke-PgSchema -Bootstrap -Plan  -EnvFile .env.production
            Invoke-PgSchema -Bootstrap -Apply -EnvFile .env.production [-AutoApprove]
            Invoke-PgSchema -Plan      -EnvFile .env.production
            Invoke-PgSchema -Apply     -EnvFile .env.production [-AutoApprove]

        pgschema.yaml (versionado) dice qué base es, qué esquemas tiene y en qué orden,
        y fija la imagen de pgschema por digest. El env file dice a qué instancia se
        apunta y con quién:

            PostgreSQL directo   PGHOST, PGPORT, PGUSER, PGPASSWORD
            Cloud SQL            CLOUDSQL_INSTANCE, DEPLOY_SERVICE_ACCOUNT, PGUSER

        En Cloud SQL se entra con autenticación IAM suplantando la cuenta de despliegue,
        por un Cloud SQL Auth Proxy que el cmdlet levanta y elimina. No hay contraseña:
        la credencial es un token de esa cuenta, válido una hora.

        pgschema, el proxy y la base de planificación corren en contenedores efímeros,
        así que los únicos requisitos son Docker y, para Cloud SQL, gcloud.

        El cmdlet no frena cambios destructivos. El control es la revisión del plan real:
        -Plan lista aparte los pasos que pueden perder datos o acceso.

    .PARAMETER Init
        Genera en el directorio actual los archivos del proyecto (pgschema.yaml,
        pgschema.toml, init.sql y .env.example) a partir de las plantillas. No
        sobrescribe los que existan y no hace ninguna acción remota (ADR 0002).

    .PARAMETER Bootstrap
        Con -Plan o -Apply, trabaja sobre el script de inicialización (clave `init` de
        pgschema.yaml) en lugar de los esquemas: roles, dueños, esquemas y permisos de
        esquema, que pgschema no gestiona. Entra con el administrador de la instancia y
        ejecuta el script en una sola transacción. -Bootstrap -Plan es un ensayo: lo
        ejecuta, muestra cada sentencia y lo deshace. -Bootstrap -Apply lo confirma.

    .PARAMETER Plan
        Muestra qué cambiaría en cada esquema. No modifica nada.

    .PARAMETER Apply
        Genera el plan en el momento y lo aplica, esquema por esquema en el orden
        declarado. Toma un candado para que no haya dos despliegues a la vez y, al
        terminar, comprueba que un nuevo plan salga vacío. -Apply:$false equivale a -Plan.

    .PARAMETER Schema
        Limita la operación a un esquema.

    .PARAMETER EnvFile
        Env file del ambiente (por omisión .env). Producción es explícita.

    .PARAMETER AutoApprove
        Aplica sin pedir confirmación. Para CI.

    .NOTES
        Requiere Docker, y gcloud cuando el destino es Cloud SQL.
        Version: 2.0.0
    #>
    [CmdletBinding(DefaultParameterSetName = 'Plan')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Init')]
        [switch]$Init,

        [Parameter(ParameterSetName = 'Plan')]
        [Parameter(ParameterSetName = 'Apply')]
        [switch]$Bootstrap,

        # No es obligatorio: Plan es el modo por omisión. Con -Bootstrap sí hay que
        # escribirlo, para que nadie ensaye o aplique sin decirlo.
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
    Show-MacssBanner -Title 'Invoke-PgSchema'

    if ($Init) {
        Copy-MacssScaffold -Cmdlet 'Invoke-PgSchema' -Files 'pgschema.yaml', 'pgschema.toml', 'init.sql', '.env.example'
        Write-Host ''
        Write-Host '  Siguiente paso: complete pgschema.yaml e init.sql, copie .env.example a .env y ejecute -Bootstrap -Plan.' -ForegroundColor Cyan
        return
    }

    if ($Bootstrap -and -not $Plan -and -not $PSBoundParameters.ContainsKey('Apply')) {
        throw '-Bootstrap va con -Plan o con -Apply: "Invoke-PgSchema -Bootstrap -Plan" ensaya el script de inicialización y lo deshace; "Invoke-PgSchema -Bootstrap -Apply" lo aplica.'
    }
    if ($Bootstrap -and $Schema) {
        throw '-Bootstrap no acepta -Schema: el script de inicialización es uno para toda la base.'
    }

    $config = Read-PgSchemaConfig
    if (-not (Test-Path -LiteralPath $EnvFile)) {
        throw "No se encontró '$EnvFile'. El env file dice a qué instancia se despliega; vea .env.example."
    }
    # Valida de paso que el nombre de la base no venga del env file (ADR 0011).
    $null = Resolve-PgDbIdentity -ProjectRoot (Get-Location).Path -EnvFile $EnvFile
    $envVars = (Read-DotEnv -Path $EnvFile).Env

    $schemas = @($config.schemas)
    if ($Schema) {
        $schemas = @($schemas | Where-Object { $_.name -eq $Schema })
        if ($schemas.Count -eq 0) {
            throw "El esquema '$Schema' no está en pgschema.yaml. Disponibles: $(@($config.schemas.name) -join ', ')"
        }
    }

    # Decide el valor de -Apply, no su presencia: -Apply:$false es un -Plan.
    $mode   = if ($Apply) { 'Apply' } else { 'Plan' }
    $target = Resolve-PgSchemaTarget -EnvVars $envVars -EnvFile $EnvFile -Init:$Bootstrap

    Write-Host "  Destino:  $($target.Label)  (desde '$EnvFile')" -ForegroundColor Cyan
    Write-Host "  Base:     $($config.database)" -ForegroundColor Cyan
    Write-Host "  Usuario:  $($target.User)" -ForegroundColor Cyan
    if (-not $Bootstrap) { Write-Host "  Esquemas: $($schemas.name -join ', ')" -ForegroundColor Cyan }
    $modeText = if ($Bootstrap) { "BOOTSTRAP $($mode.ToUpper())" } else { $mode.ToUpper() }
    Write-Host "  Modo:     $modeText" -ForegroundColor $(if ($mode -eq 'Plan') { 'Cyan' } else { 'Yellow' })
    Write-Host ''

    $session = $null
    try {
        if ($Bootstrap) {
            if (-not $config.init) { throw "pgschema.yaml no declara 'init' (el script de inicialización)." }
            if (-not (Test-Path -LiteralPath $config.init)) { throw "No existe el script de inicialización '$($config.init)'." }

            # El script corre en una sola transacción: no puede traer la suya.
            $problems = @(Get-PgSchemaInitScriptProblem -Lines (Get-Content -LiteralPath $config.init))
            if ($problems.Count -gt 0) {
                throw "'$($config.init)' no puede correr dentro de la transacción de -Bootstrap:`n  $($problems -join "`n  ")`nQuite esas líneas: -Bootstrap abre la transacción, y -Plan la deshace o -Apply la confirma."
            }
            $vars = @(Get-PgSchemaInitVariable -Config $config -EnvVars $envVars)

            if ($mode -eq 'Apply' -and -not (Confirm-MacssChange -Action "Inicializar '$($config.database)' en '$($target.Label)' con $($config.init)" -AutoApprove:$AutoApprove)) {
                Write-Host '  Cancelado.' -ForegroundColor Yellow
                return
            }

            $session = New-PgSchemaSession -Config $config -Target $target -SourceDir (Get-Location).Path
            if ($mode -eq 'Apply') { Lock-PgSchemaDeploy -Session $session }

            $wrapper = Join-Path $session.Plans 'bootstrap.sql'
            [IO.File]::WriteAllText($wrapper, (Get-PgSchemaBootstrapScript -Variables $vars -ScriptPath '/tmp/init.sql' -Rollback:($mode -eq 'Plan')))
            foreach ($copy in @(@((Join-Path $session.Stage $config.init), '/tmp/init.sql'), @($wrapper, '/tmp/bootstrap.sql'))) {
                $cp = Invoke-PgSchemaDocker -Arguments @('cp', $copy[0], "$($session.Plan):$($copy[1])")
                if ($cp.ExitCode -ne 0) { throw "No se pudo copiar $($config.init): $($cp.Output -join ' ')" }
            }

            # Los valores (contraseñas en DEV) viajan por el entorno, no por la línea de órdenes.
            $secrets = @{}
            foreach ($v in $vars) { $secrets[$v.EnvName] = $v.Value }
            $r = Invoke-PgSchemaSql -Session $session -File '/tmp/bootstrap.sql' -Environment $secrets -Echo -NoThrow
            $complete = $r.Output -contains $script:PgSchemaBootstrapMark
            $hidden = @($vars | Where-Object Secret | ForEach-Object Value)
            $r.Output | Where-Object { $_ -ne $script:PgSchemaBootstrapMark } | ForEach-Object {
                Write-Host "  $(Hide-PgSchemaSecret -Line $_ -Secrets $hidden)"
            }
            Write-Host ''

            $nothing = if ($mode -eq 'Plan') { 'El ensayo falló' } else { 'No se aplicó ningún cambio' }
            if ($r.ExitCode -ne 0) {
                $why = if (($r.Output -join "`n") -match 'cannot run inside a transaction block') {
                    ' El script tiene una sentencia que PostgreSQL no ejecuta dentro de una transacción (CREATE DATABASE, VACUUM, CREATE INDEX CONCURRENTLY, ALTER SYSTEM): no va en el script de inicialización.'
                }
                elseif (($r.Output -join "`n") -match 'invalid command \\getenv') {
                    ' plan_image debe traer psql 15 o superior.'
                }
                else { '' }
                throw "El script de inicialización falló en '$($target.Label)'. $nothing.$why"
            }
            if (-not $complete) {
                throw "El script de inicialización terminó antes del final (por ejemplo con \quit). $nothing."
            }
            if ($mode -eq 'Plan') {
                Write-Host '  Ensayo terminado: no se aplicó ningún cambio.' -ForegroundColor Green
            }
            else {
                Write-Host '  Inicialización aplicada.' -ForegroundColor Green
            }
            return
        }

        $session = New-PgSchemaSession -Config $config -Target $target -SourceDir (Get-Location).Path

        if ($mode -eq 'Apply') { Lock-PgSchemaDeploy -Session $session }

        # La base de planificación parte con la estructura del destino, para que las
        # referencias entre esquemas (vistas, funciones SQL) se resuelvan.
        Sync-PgSchemaPlanDatabase -Session $session

        # Se planifican todos antes de tocar el primero, para que un error en el último
        # esquema no se descubra con los anteriores ya aplicados. Un esquema que depende
        # de objetos que otro todavía no creó no se puede planificar hasta aplicar ese
        # otro: queda diferido, y su plan se muestra y se confirma en el momento de aplicarlo.
        # Cada plan se guarda con la huella del esquema: -Apply ejecuta ese archivo, no
        # un plan nuevo, así que aplica exactamente lo que se mostró.
        $pending  = @()
        $deferred = @()
        $risky    = @()
        $blocked  = @()
        foreach ($s in $schemas) {
            Write-Host "  ─── $($s.name) ───" -ForegroundColor Magenta
            $r = Invoke-PgSchemaTool -Session $session -Action plan -SchemaEntry $s -ExtraArgs @('--output-human', 'stdout') `
                -PlanFile (Join-Path $session.Plans "$($s.name).json")
            # Solo se difiere por una causa: el esquema referencia un objeto de otro esquema
            # que todavía no existe en el destino y que un esquema anterior va a crear.
            # Cualquier otro fallo del plan es un error y detiene todo antes de aplicar.
            # Con una columna el error no dice de qué esquema es la tabla: se difiere si
            # algún esquema anterior tiene cambios. Si al replanificar sigue faltando, es un error.
            $missingTable  = Get-PgSchemaMissingReference -Output $r.Output
            $missingColumn = if (-not $missingTable) { Get-PgSchemaMissingColumn -Output $r.Output }
            $canDefer = $r.ExitCode -ne 0 -and (
                ($missingTable -and ($pending.name -contains ($missingTable -split '\.')[0])) -or
                ($missingColumn -and $pending.Count -gt 0))
            if (-not $canDefer) { $r.Output | ForEach-Object { Write-Host "  $_" } }
            Write-Host ''
            if ($r.ExitCode -ne 0) {
                if (-not $canDefer) { throw "pgschema plan falló en el esquema '$($s.name)' (código $($r.ExitCode))." }
                $what = if ($missingTable) { "'$missingTable'" } else { "la columna '$missingColumn'" }
                Write-Host "  '$($s.name)' referencia $what, que todavía no existe: se planifica después de aplicar $($pending.name -join ', ')." -ForegroundColor Yellow
                Write-Host ''
                $deferred += $s.name
                $pending  += $s
                continue
            }
            if (-not (Test-PgSchemaPlanEmpty -Output $r.Output)) {
                $pending += $s
                Get-PgSchemaRiskyStep -Output $r.Output | ForEach-Object {
                    $risky += [pscustomobject]@{ Esquema = $s.name; Motivo = $_.Motivo; Sentencia = $_.Sentencia }
                }
                $blocked += @(Get-PgSchemaBlockedTypeChange -Session $session -Output $r.Output -Schema $s.name)
            }
        }

        Write-PgSchemaRiskyStep -Risky $risky
        Write-PgSchemaBlockedTypeChange -Blocked $blocked

        if ($pending.Count -eq 0) {
            Write-Host '  Sin cambios: la base ya coincide con el repositorio.' -ForegroundColor Green
            return
        }
        Write-Host "  Con cambios: $($pending.name -join ', ')" -ForegroundColor Yellow
        if ($deferred.Count -gt 0) {
            Write-Host "  Plan diferido (se muestra y se confirma al aplicar): $($deferred -join ', ')" -ForegroundColor Yellow
        }
        if ($mode -eq 'Plan') { return }

        # Se detiene antes de tocar el primer esquema: fallaría a mitad, con otros ya aplicados.
        if ($blocked.Count -gt 0) {
            throw "El plan tiene $($blocked.Count) cambio(s) de tipo sobre columnas usadas por vistas, que pgschema no puede aplicar. No se aplicó nada."
        }

        if (-not (Confirm-MacssChange -Action "Aplicar a '$($config.database)' en '$($target.Label)': $($pending.name -join ', ')" -AutoApprove:$AutoApprove)) {
            Write-Host '  Cancelado.' -ForegroundColor Yellow
            return
        }
        Write-Host ''

        $applyArgs = @('--auto-approve')
        if ($config.lock_timeout) { $applyArgs += '--lock-timeout', [string]$config.lock_timeout }

        $done    = @()
        $applied = @()
        foreach ($s in $pending) {
            # pgschema no aplica todo en una transacción: en cada corte se dice qué quedó hecho.
            $doneText = if ($done.Count) { $done -join ', ' } else { 'ninguno' }
            $planFile = Join-Path $session.Plans "$($s.name).json"

            if ($deferred -contains $s.name) {
                # Recién ahora existe aquello de lo que depende: se planifica, se muestra
                # y se confirma como cualquier otro, antes de tocarlo.
                Write-Host "  ─── $($s.name) (plan diferido) ───" -ForegroundColor Magenta
                $r = Invoke-PgSchemaTool -Session $session -Action plan -SchemaEntry $s -ExtraArgs @('--output-human', 'stdout') -PlanFile $planFile
                $r.Output | ForEach-Object { Write-Host "  $_" }
                Write-Host ''
                if ($r.ExitCode -ne 0) {
                    throw "pgschema plan falló en el esquema diferido '$($s.name)' (código $($r.ExitCode)). Esquemas ya aplicados: $doneText."
                }
                if (Test-PgSchemaPlanEmpty -Output $r.Output) {
                    $done += $s.name
                    continue
                }
                Write-PgSchemaRiskyStep -Risky @(Get-PgSchemaRiskyStep -Output $r.Output | ForEach-Object {
                        [pscustomobject]@{ Esquema = $s.name; Motivo = $_.Motivo; Sentencia = $_.Sentencia }
                    })
                $blockedHere = @(Get-PgSchemaBlockedTypeChange -Session $session -Output $r.Output -Schema $s.name)
                if ($blockedHere.Count -gt 0) {
                    Write-PgSchemaBlockedTypeChange -Blocked $blockedHere
                    throw "El plan del esquema diferido '$($s.name)' tiene $($blockedHere.Count) cambio(s) de tipo sobre columnas usadas por vistas, que pgschema no puede aplicar. A '$($s.name)' no se le aplicó nada. Esquemas ya aplicados: $doneText."
                }
                if (-not (Confirm-MacssChange -Action "Aplicar a '$($config.database)' en '$($target.Label)' el esquema diferido: $($s.name)" -AutoApprove:$AutoApprove)) {
                    Write-Host "  Cancelado en '$($s.name)'. Esquemas ya aplicados: $doneText." -ForegroundColor Yellow
                    return
                }
                Write-Host ''
            }

            Write-Host "  ─── aplicando $($s.name) ───" -ForegroundColor Magenta
            $r = Invoke-PgSchemaTool -Session $session -Action apply -SchemaEntry $s -ExtraArgs $applyArgs -PlanFile $planFile
            $r.Output | ForEach-Object { Write-Host "  $_" }
            Write-Host ''
            if ($r.ExitCode -ne 0) {
                if (Test-PgSchemaFingerprintMismatch -Output $r.Output) {
                    throw "El esquema '$($s.name)' cambió en '$($target.Label)' después de mostrarse su plan: no se le aplicó nada. Esquemas ya aplicados: $doneText. Repita la orden para ver y aplicar el plan actual."
                }
                throw "pgschema apply falló en '$($s.name)'. Esquemas ya aplicados: $doneText. '$($s.name)' puede haber quedado a medias: revise con -Plan."
            }
            $done    += $s.name
            $applied += $s.name
            # El siguiente esquema puede leer lo que este acaba de crear.
            if ($done.Count -lt $pending.Count) { Sync-PgSchemaPlanDatabase -Session $session }
        }
        Sync-PgSchemaPlanDatabase -Session $session

        # Verificación: un plan nuevo debe salir vacío, y lo que el plan no ve se consulta.
        $problems = @()
        foreach ($s in $pending) {
            $r = Invoke-PgSchemaTool -Session $session -Action plan -SchemaEntry $s -ExtraArgs @('--output-human', 'stdout')
            if ($r.ExitCode -ne 0 -or -not (Test-PgSchemaPlanEmpty -Output $r.Output)) {
                $problems += "El esquema '$($s.name)' sigue con cambios pendientes después de aplicar."
            }
        }
        $problems += @(Test-PgSchemaPostApply -Session $session -Schemas @($pending.name))

        if ($problems.Count -gt 0) {
            $problems | ForEach-Object { Write-Host "  ✗ $_" -ForegroundColor Red }
            throw "Se aplicó, pero la verificación encontró $($problems.Count) problema(s)."
        }
        Write-Host "  Aplicado y verificado: $($applied -join ', ')" -ForegroundColor Green
    }
    finally {
        Remove-PgSchemaSession -Session $session
        Write-Host ''
    }
}
