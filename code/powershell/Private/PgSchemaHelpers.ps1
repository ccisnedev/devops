# PgSchemaHelpers.ps1
# Soporte de Invoke-PgSchema: configuración, sesión de contenedores y verificación.
#
# Todo corre en contenedores dentro de una red propia de cada invocación:
#   <id>-plan     postgres efímero: base de planificación y cliente psql
#   <id>-target   Cloud SQL Auth Proxy (solo si el destino es Cloud SQL)
#   pgschema      un contenedor por orden, desde la imagen fijada por digest
#
# Los archivos entran con `docker cp`, nunca con montajes: así funciona igual en
# una máquina con Docker Desktop y en un runner que usa el Docker de su servidor,
# donde las rutas del runner no existen para los contenedores que levanta.

$script:PgSchemaDefaultProxyImage = 'gcr.io/cloud-sql-connectors/cloud-sql-proxy:2.26.0'
$script:PgSchemaDefaultPlanImage  = 'postgres:16'
$script:PgSchemaLockKey           = 'macss-devops/pgschema'

function Read-PgSchemaConfig {
    <#
    .SYNOPSIS
        Lee y valida pgschema.yaml (identidad de la base y forma de desplegarla).
    #>
    [CmdletBinding()]
    param([string]$Path = '.\pgschema.yaml')

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "No se encontró '$Path'. Invoke-PgSchema se ejecuta desde la carpeta de la base (code/db)."
    }
    if (-not (Get-Command -Name ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
        try { Import-Module powershell-yaml -ErrorAction Stop | Out-Null }
        catch { throw "Falta el módulo 'powershell-yaml'. Instale con: Install-Module powershell-yaml -Scope CurrentUser -Force" }
    }

    $config = ConvertFrom-Yaml (Get-Content -LiteralPath $Path -Raw)

    foreach ($key in 'database', 'image') {
        if (-not $config[$key]) { throw "'$Path' no declara '$key'." }
    }
    if ($config.image -notmatch '@sha256:[0-9a-f]{64}$') {
        throw "'image' en '$Path' debe fijar pgschema por digest (imagen@sha256:...). Una etiqueta puede cambiar de contenido sin aviso."
    }
    if (-not $config.schemas -or @($config.schemas).Count -eq 0) {
        throw "'$Path' no tiene la lista 'schemas' (en orden de dependencia)."
    }
    foreach ($s in $config.schemas) {
        if (-not $s.name) { throw "Cada esquema en '$Path' debe tener 'name'." }
        if (-not $s.file) { throw "El esquema '$($s.name)' en '$Path' no tiene 'file'." }
        if (-not (Test-Path -LiteralPath $s.file)) { throw "El esquema '$($s.name)' apunta a '$($s.file)', que no existe." }
    }
    # Los nombres de esquema llegan a una orden de shell dentro del contenedor.
    foreach ($name in @($config.schemas.name) + @($config.plan_seed_schemas | Where-Object { $_ })) {
        if ("$name" -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
            throw "El nombre de esquema '$name' en '$Path' no es válido: use letras, dígitos y guion bajo."
        }
    }
    if (-not $config.plan_image)  { $config.plan_image  = $script:PgSchemaDefaultPlanImage }
    if (-not $config.proxy_image) { $config.proxy_image = $script:PgSchemaDefaultProxyImage }

    return $config
}

function Resolve-PgSchemaTarget {
    <#
    .SYNOPSIS
        Traduce el env file a un destino: PostgreSQL directo o Cloud SQL por el Auth Proxy.
    .OUTPUTS
        Hashtable: Kind (direct|cloudsql), Label, User, Password, Iam, Host, Port, Instance, ServiceAccount.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$EnvVars,
        [Parameter(Mandatory)][string]$EnvFile,
        [switch]$Init
    )

    $user = if ($Init) { $EnvVars['PGINIT_USER'] } else { $EnvVars['PGUSER'] }
    if (-not $user) {
        $key = if ($Init) { 'PGINIT_USER' } else { 'PGUSER' }
        throw "'$EnvFile' no define $key."
    }

    if ($EnvVars['CLOUDSQL_INSTANCE']) {
        if ($EnvVars['PGHOST']) {
            throw "'$EnvFile' define CLOUDSQL_INSTANCE y PGHOST a la vez. El destino es uno: Cloud SQL (CLOUDSQL_INSTANCE) o PostgreSQL directo (PGHOST)."
        }
        if ($EnvVars['CLOUDSQL_INSTANCE'] -notmatch '^[^:]+:[^:]+:[^:]+$') {
            throw "CLOUDSQL_INSTANCE debe tener la forma <proyecto>:<region>:<instancia>."
        }
        if (-not $EnvVars['DEPLOY_SERVICE_ACCOUNT']) {
            throw "'$EnvFile' define CLOUDSQL_INSTANCE pero no DEPLOY_SERVICE_ACCOUNT, la cuenta con la que se despliega."
        }
        return @{
            Kind           = 'cloudsql'
            Label          = $EnvVars['CLOUDSQL_INSTANCE']
            Instance       = $EnvVars['CLOUDSQL_INSTANCE']
            ServiceAccount = $EnvVars['DEPLOY_SERVICE_ACCOUNT']
            User           = $user
            Iam            = (-not $Init)
            Password       = if ($Init) { Resolve-PgSchemaInitPassword -EnvVars $EnvVars -EnvFile $EnvFile } else { $null }
        }
    }

    if (-not $EnvVars['PGHOST']) {
        throw "'$EnvFile' no define el destino: CLOUDSQL_INSTANCE (Cloud SQL) o PGHOST (PostgreSQL directo)."
    }
    $pgHost = $EnvVars['PGHOST']
    $port   = if ($EnvVars['PGPORT']) { $EnvVars['PGPORT'] } else { '5432' }

    # TLS de la conexión directa: lo decide el env file. `prefer` (el valor por omisión de
    # libpq) no verifica el certificado y acepta una conexión sin cifrar.
    $sslMode = if ($EnvVars['PGSSLMODE']) { $EnvVars['PGSSLMODE'] } else { 'prefer' }
    if ($sslMode -notin 'disable', 'allow', 'prefer', 'require', 'verify-ca', 'verify-full') {
        throw "PGSSLMODE='$sslMode' en '$EnvFile' no es válido: disable, allow, prefer, require, verify-ca o verify-full."
    }
    $rootCert = $EnvVars['PGSSLROOTCERT']
    if ($sslMode -in 'verify-ca', 'verify-full' -and -not $rootCert) {
        throw "PGSSLMODE=$sslMode en '$EnvFile' necesita PGSSLROOTCERT: la ruta del certificado raíz con el que se verifica el servidor."
    }
    if ($rootCert -and -not (Test-Path -LiteralPath $rootCert -PathType Leaf)) {
        throw "PGSSLROOTCERT en '$EnvFile' apunta a '$rootCert', que no existe."
    }
    return @{
        Kind     = 'direct'
        SslMode  = $sslMode
        SslRootCert = if ($rootCert) { (Resolve-Path -LiteralPath $rootCert).Path } else { $null }
        Label    = "${pgHost}:$port"
        # Desde un contenedor, el `localhost` de quien despliega es el anfitrión.
        Host     = if ($pgHost -in 'localhost', '127.0.0.1', '::1') { 'host.docker.internal' } else { $pgHost }
        Port     = $port
        User     = $user
        Iam      = $false
        Password = if ($Init) { Resolve-PgSchemaInitPassword -EnvVars $EnvVars -EnvFile $EnvFile } else { $EnvVars['PGPASSWORD'] }
    }
}

function Resolve-PgSchemaInitPassword {
    <#
    .SYNOPSIS
        Contraseña del administrador que inicializa: del env file (DEV) o de Secret Manager.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$EnvVars, [Parameter(Mandatory)][string]$EnvFile)

    if ($EnvVars['PGINIT_PASSWORD']) { return $EnvVars['PGINIT_PASSWORD'] }
    $secret = $EnvVars['PGINIT_PASSWORD_SECRET']
    if (-not $secret) {
        throw "'$EnvFile' no define PGINIT_PASSWORD ni PGINIT_PASSWORD_SECRET (projects/<p>/secrets/<s>/versions/<n>)."
    }
    if ($secret -notmatch '^projects/[^/]+/secrets/[^/]+/versions/[^/]+$') {
        throw "PGINIT_PASSWORD_SECRET debe tener la forma projects/<proyecto>/secrets/<secreto>/versions/<n>."
    }
    $value = & gcloud secrets versions access $secret 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $value) {
        throw "No se pudo leer el secreto '$secret' con la identidad actual de gcloud."
    }
    return ($value | Out-String).Trim()
}

function Get-PgSchemaAccessToken {
    <#
    .SYNOPSIS
        Token de la cuenta de despliegue, por suplantación. Igual para una persona y para CI.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ServiceAccount)

    $gcloudArgs = @('auth', 'print-access-token', "--impersonate-service-account=$ServiceAccount")
    $token = & gcloud @gcloudArgs 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $token) {
        throw "No se pudo obtener un token de '$ServiceAccount'. La identidad actual de gcloud necesita permiso para suplantarla (roles/iam.serviceAccountTokenCreator o roles/iam.workloadIdentityUser)."
    }
    return ($token | Out-String).Trim()
}

function Invoke-PgSchemaDocker {
    <#
    .SYNOPSIS
        Ejecuta docker y devuelve salida y código; nunca lanza por sí mismo.
    .DESCRIPTION
        Los secretos viajan por -Environment y se pasan a docker como `-e NOMBRE`
        (sin valor), para que no aparezcan en la línea de órdenes.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Arguments, [hashtable]$Environment = @{})

    $previous = @{}
    foreach ($k in $Environment.Keys) {
        $previous[$k] = [Environment]::GetEnvironmentVariable($k)
        [Environment]::SetEnvironmentVariable($k, [string]$Environment[$k])
    }
    try {
        $output = & docker @Arguments 2>&1 | ForEach-Object { "$_" }
        return [pscustomobject]@{ Output = @($output); ExitCode = $LASTEXITCODE }
    }
    finally {
        foreach ($k in $previous.Keys) { [Environment]::SetEnvironmentVariable($k, $previous[$k]) }
    }
}

function New-PgSchemaSession {
    <#
    .SYNOPSIS
        Levanta la red, la base de planificación y, si hace falta, el proxy a Cloud SQL.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][hashtable]$Target,
        [Parameter(Mandatory)][string]$SourceDir
    )

    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        throw 'Invoke-PgSchema necesita Docker: pgschema y la base de planificación corren en contenedores.'
    }

    $id = 'macss-pgs-' + ([guid]::NewGuid().ToString('N').Substring(0, 10))
    $session = @{
        Id         = $id
        Network    = $id
        Plan       = "$id-plan"
        Proxy      = $null
        Config     = $Config
        Target     = $Target
        Stage      = Join-Path ([IO.Path]::GetTempPath()) $id
        Plans      = Join-Path ([IO.Path]::GetTempPath()) "$id-plans"
        PlanPass   = [guid]::NewGuid().ToString('N')
        TargetHost = $Target.Host
        TargetPort = $Target.Port
    }

    # Cualquier fallo a partir de aquí limpia lo que ya se levantó: la sesión no llega
    # a quien llama, así que nadie más podría hacerlo.
    try {
        # Copia de trabajo sin env files: lo único que no debe entrar a un contenedor.
        New-Item -ItemType Directory -Path $session.Stage -Force | Out-Null
        New-Item -ItemType Directory -Path $session.Plans -Force | Out-Null
        Get-ChildItem -LiteralPath $SourceDir -Force |
            Where-Object { $_.Name -notlike '.env*' -and $_.Name -ne '.git' } |
            Copy-Item -Destination $session.Stage -Recurse -Force

        $r = Invoke-PgSchemaDocker -Arguments @('network', 'create', $session.Network)
        if ($r.ExitCode -ne 0) { throw "No se pudo crear la red de Docker: $($r.Output -join ' ')" }

        $r = Invoke-PgSchemaDocker -Environment @{ POSTGRES_PASSWORD = $session.PlanPass } -Arguments @(
            'run', '-d', '--name', $session.Plan, '--network', $session.Network,
            '--add-host', 'host.docker.internal:host-gateway',
            '-e', 'POSTGRES_PASSWORD', '-e', 'POSTGRES_DB=plan', $Config.plan_image)
        if ($r.ExitCode -ne 0) { throw "No se pudo levantar la base de planificación ($($Config.plan_image)): $($r.Output -join ' ')" }

        if ($Target.Kind -ne 'cloudsql' -and $Target.SslRootCert) {
            $r = Invoke-PgSchemaDocker -Arguments @('cp', $Target.SslRootCert, "$($session.Plan):$script:PgSchemaRootCertPath")
            if ($r.ExitCode -ne 0) { throw "No se pudo copiar el certificado raíz (PGSSLROOTCERT) a la sesión: $($r.Output -join ' ')" }
        }

        if ($Target.Kind -eq 'cloudsql') {
            $session.Proxy = "$id-target"
            # El proxy solo transporta: recibe un token de la cuenta de despliegue para
            # hablar con la API de Cloud SQL. La autenticación IAM es manual, es decir, el
            # mismo token entra como contraseña del usuario IAM. No se usa --auto-iam-authn
            # porque con un token fijo el proxy no conoce su vencimiento, da por vencido su
            # certificado y lo renueva en cada conexión hasta agotar la cuota de la API.
            # El token dura una hora: es el techo de duración de un despliegue.
            $token     = Get-PgSchemaAccessToken -ServiceAccount $Target.ServiceAccount
            $proxyEnv  = @{ CSQL_PROXY_TOKEN = $token }
            if ($Target.Iam) { $Target.Password = $token }
            $proxyArgs = @('run', '-d', '--name', $session.Proxy, '--network', $session.Network, '-e', 'CSQL_PROXY_TOKEN',
                $Config.proxy_image, '--address', '0.0.0.0', '--port', '5432', $Target.Instance)
            $r = Invoke-PgSchemaDocker -Environment $proxyEnv -Arguments $proxyArgs
            if ($r.ExitCode -ne 0) { throw "No se pudo levantar el Cloud SQL Auth Proxy: $($r.Output -join ' ')" }
            $session.TargetHost = $session.Proxy
            $session.TargetPort = '5432'
        }

        # La base de planificación arranca dos veces (initdb y luego el servidor real):
        # se espera a que acepte conexiones por red, no por el socket local.
        $ready = $false
        foreach ($i in 1..60) {
            $r = Invoke-PgSchemaDocker -Arguments @('exec', $session.Plan, 'pg_isready', '-h', '127.0.0.1', '-U', 'postgres', '-d', 'plan')
            if ($r.ExitCode -eq 0) { $ready = $true; break }
            Start-Sleep -Seconds 1
        }
        if (-not $ready) { throw 'La base de planificación no quedó lista en 60 s.' }

        # Y a que el destino responda: valida red, proxy, token y usuario de una vez.
        $last = $null
        foreach ($i in 1..30) {
            $last = Invoke-PgSchemaSql -Session $session -Sql 'select 1' -NoThrow
            if ($last.ExitCode -eq 0) { return $session }
            Start-Sleep -Seconds 2
        }
        $detail = ($last.Output -join ' ')
        if ($session.Proxy) {
            $log = (Invoke-PgSchemaDocker -Arguments @('logs', '--tail', '15', $session.Proxy)).Output -join "`n"
            $detail = "$detail`n$log"
        }
        throw "No se pudo conectar a '$($Target.Label)' como '$($Target.User)':`n$detail"
    }
    catch {
        Remove-PgSchemaSession -Session $session
        throw
    }
}

function Remove-PgSchemaSession {
    [CmdletBinding()]
    param($Session)
    if (-not $Session) { return }
    foreach ($c in @($Session.Plan, $Session.Proxy) | Where-Object { $_ }) {
        Invoke-PgSchemaDocker -Arguments @('rm', '-f', '-v', $c) | Out-Null
    }
    Invoke-PgSchemaDocker -Arguments @('network', 'rm', $Session.Network) | Out-Null
    foreach ($dir in @($Session.Stage, $Session.Plans) | Where-Object { $_ }) {
        if (Test-Path -LiteralPath $dir) {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# Ruta del certificado raíz (PGSSLROOTCERT) dentro de los contenedores.
$script:PgSchemaRootCertPath = '/tmp/macss-root.crt'

function Get-PgSchemaSslMode {
    <#
    .SYNOPSIS
        Modo TLS de la conexión al destino.
    .DESCRIPTION
        Por el proxy de Cloud SQL es `disable`: el proxy ya cifra el tramo. En conexión
        directa es PGSSLMODE del env file, y `prefer` si no lo define.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)]$Session)

    if ($Session.Proxy) { return 'disable' }
    if ($Session.Target.SslMode) { return [string]$Session.Target.SslMode }
    return 'prefer'
}

function Get-PgSchemaConnString {
    param([Parameter(Mandatory)]$Session)
    $conn = "host=$($Session.TargetHost) port=$($Session.TargetPort) dbname=$($Session.Config.database) user=$($Session.Target.User) sslmode=$(Get-PgSchemaSslMode -Session $Session) connect_timeout=10"
    if (-not $Session.Proxy -and $Session.Target.SslRootCert) { $conn += " sslrootcert=$script:PgSchemaRootCertPath" }
    return $conn
}

function Invoke-PgSchemaSql {
    <#
    .SYNOPSIS
        Ejecuta SQL (o un archivo ya copiado al contenedor) en el destino con psql.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Session,
        [string]$Sql,
        [string]$File,
        [string[]]$Variables = @(),
        # Variables de entorno para psql (secretos): viajan como `-e NOMBRE`, sin valor.
        [hashtable]$Environment = @{},
        # Muestra cada sentencia que psql envía al servidor.
        [switch]$Echo,
        [switch]$NoThrow
    )

    $psql = @('exec', '-e', 'PGPASSWORD')
    foreach ($k in $Environment.Keys) { $psql += '-e', $k }
    $psql += $Session.Plan, 'psql', (Get-PgSchemaConnString -Session $Session), '-X', '-v', 'ON_ERROR_STOP=1', '-At'
    if ($Echo) { $psql += '-e' }
    foreach ($v in $Variables) { $psql += '-v', $v }
    if ($File) { $psql += '-f', $File } else { $psql += '-c', $Sql }

    $processEnv = @{ PGPASSWORD = [string]$Session.Target.Password }
    foreach ($k in $Environment.Keys) { $processEnv[$k] = [string]$Environment[$k] }
    $r = Invoke-PgSchemaDocker -Arguments $psql -Environment $processEnv
    if ($r.ExitCode -ne 0 -and -not $NoThrow) {
        throw "psql falló contra '$($Session.Target.Label)':`n$($r.Output -join "`n")"
    }
    return $r
}

function Get-PgSchemaInitVariable {
    <#
    .SYNOPSIS
        Variables de psql que recibe el script de inicialización, con la variable de entorno que lleva cada valor.
    .DESCRIPTION
        Sale de `init_vars` de pgschema.yaml (variable de psql -> clave del env file). Las
        que el ambiente no define no se devuelven (por ejemplo, las contraseñas en la nube).
        Los valores viajan por el entorno del proceso, nunca por la línea de órdenes.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][hashtable]$EnvVars)

    if (-not $Config.init_vars) { return }
    foreach ($name in ($Config.init_vars.Keys | Sort-Object)) {
        if ("$name" -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
            throw "init_vars: '$name' no es un nombre de variable de psql válido (letras, dígitos y guion bajo)."
        }
        $value = $EnvVars[$Config.init_vars[$name]]
        if ($value) {
            [pscustomobject]@{
                Name    = "$name"
                EnvName = "MACSS_INIT_$("$name".ToUpperInvariant())"
                Value   = [string]$value
                # Por el nombre de la variable o de su clave en el env file.
                Secret  = [bool]("$name $($Config.init_vars[$name])" -match '(?i)pass|pwd|secret|token|clave|contrasen|key')
            }
        }
    }
}

function Hide-PgSchemaSecret {
    <#
    .SYNOPSIS
        Reemplaza en una línea de salida los valores secretos por ***.
    .DESCRIPTION
        psql muestra cada sentencia que envía, también un ALTER ROLE ... PASSWORD '...'.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Line, [AllowEmptyCollection()][string[]]$Secrets = @())

    foreach ($secret in @($Secrets | Where-Object { $_ } | Sort-Object Length -Descending)) {
        $Line = $Line.Replace($secret, '***').Replace(($secret -replace "'", "''"), '***')
    }
    return $Line
}

function Get-PgSchemaInitScriptProblem {
    <#
    .SYNOPSIS
        Motivos por los que un script de inicialización no puede correr dentro de la transacción de -Bootstrap.
    .DESCRIPTION
        -Bootstrap ejecuta el script en una sola transacción: -Plan la deshace y -Apply la
        confirma. Un COMMIT propio confirmaría el ensayo, y un \connect saldría de la
        transacción. No evalúa cuerpos entre marcas de dólar (el BEGIN de un DO es otra cosa).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowEmptyCollection()][AllowEmptyString()][string[]]$Lines)

    $bodyTag = $null
    $n = 0
    foreach ($line in @($Lines)) {
        $n++
        $tags = @([regex]::Matches($line, '\$[A-Za-z_]*\$') | ForEach-Object Value)
        if ($bodyTag) {
            if ($tags -contains $bodyTag) { $bodyTag = $null }
            continue
        }
        if ($tags.Count -gt 0) {
            $first = $tags[0]
            if (@($tags | Where-Object { $_ -eq $first }).Count % 2 -eq 1) { $bodyTag = $first }
            continue
        }
        if ($line -match '^\s*--') { continue }
        if ($line -match '^\s*(BEGIN|START\s+TRANSACTION|COMMIT|ROLLBACK|END\s+(TRANSACTION|WORK)|ABORT)\b') {
            "línea ${n}: control de transacciones propio ($($line.Trim()))"
        }
        elseif ($line -match '^\s*\\(c|connect)\b') {
            "línea ${n}: cambia de conexión ($($line.Trim()))"
        }
    }
}

function Get-PgSchemaBootstrapScript {
    <#
    .SYNOPSIS
        Envoltorio de psql que corre el script de inicialización en una transacción.
    .DESCRIPTION
        Lee cada variable del entorno con \getenv (psql 15 o superior), abre la
        transacción, incluye el script y la deshace (-Rollback, el ensayo) o la confirma.
        La marca final permite saber que el script llegó al final: un \quit a mitad
        termina psql sin confirmar nada.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyCollection()][object[]]$Variables = @(),
        [Parameter(Mandatory)][string]$ScriptPath,
        [switch]$Rollback
    )

    $lines = @('\set ON_ERROR_STOP on')
    foreach ($v in $Variables) { $lines += "\getenv $($v.Name) $($v.EnvName)" }
    $lines += 'BEGIN;'
    $lines += "\i $ScriptPath"
    $lines += $(if ($Rollback) { 'ROLLBACK;' } else { 'COMMIT;' })
    $lines += "\echo $script:PgSchemaBootstrapMark"
    return ($lines -join "`n") + "`n"
}

$script:PgSchemaBootstrapMark = 'MACSS_BOOTSTRAP_COMPLETO'

function Test-PgSchemaConnectionError {
    <#
    .SYNOPSIS
        Dice si la salida de pgschema corresponde a un fallo al ABRIR la conexión con el destino.
    .DESCRIPTION
        pgschema abre varias conexiones por esquema. Con una red inestable o un túnel que
        reinicia una conexión, una de ellas falla antes de que la herramienta haga nada; en ese
        caso repetir la orden es seguro, también para apply: aplica el plan guardado, y pgschema
        lo rechaza por su huella si el esquema ya no está como cuando se planificó. Un corte a
        mitad de una sentencia no entra aquí: no se sabe qué alcanzó a ejecutarse.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyCollection()][string[]]$Output)

    if (-not $Output) { return $false }
    return [bool](($Output -join "`n") -match 'failed to connect to|failed to ping database')
}

function Get-PgSchemaSeedSchema {
    <#
    .SYNOPSIS
        Esquemas cuya estructura se copia a la base de planificación.
    .DESCRIPTION
        Los que el despliegue administra (schemas) más los que declare plan_seed_schemas:
        esquemas ajenos que los propios leen y que quien despliega puede leer.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)]$Config)

    $names = @($Config.schemas | ForEach-Object { $_.name }) + @($Config.plan_seed_schemas | Where-Object { $_ })
    return [string[]]@($names | ForEach-Object { "$_" } | Select-Object -Unique)
}

function Get-PgSchemaSeedScript {
    <#
    .SYNOPSIS
        Orden de shell que rehace la base de planificación con la estructura de los esquemas dados.
    .DESCRIPTION
        Termina con 3 si pg_dump no pudo leer el destino: la base de planificación queda
        vacía y la causa sale por la salida. Cualquier otro código distinto de 0 es un
        fallo de la propia base de planificación.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Conn, [Parameter(Mandatory)][string[]]$Schemas)

    $only = ($Schemas | ForEach-Object { "--schema=$_" }) -join ' '
    # Con --schema, pg_dump omite CREATE EXTENSION; --extension='*' las vuelve a incluir.
    # Sin ellas, pgschema no valida un índice gin_trgm_ops ni una columna citext.
    return @(
        "pg_dump '$Conn' --schema-only --no-owner --no-privileges --no-comments $only --extension='*' -f /tmp/seed.sql 2>/tmp/seed.err"
        'dumped=$?'
        'psql -h 127.0.0.1 -U postgres -d postgres -X -q -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS plan WITH (FORCE)" -c "CREATE DATABASE plan" || exit 1'
        'if [ $dumped -ne 0 ]; then cat /tmp/seed.err; exit 3; fi'
        # La copia es de apoyo: un objeto que no se pueda recrear aquí (una extensión que
        # la imagen no trae, por ejemplo) no detiene el plan; si hacía falta, pgschema lo dirá.
        'psql -h 127.0.0.1 -U postgres -d plan -X -q -v ON_ERROR_STOP=0 -f /tmp/seed.sql >/dev/null 2>&1 || true'
    ) -join "`n"
}

function Sync-PgSchemaPlanDatabase {
    <#
    .SYNOPSIS
        Deja la base de planificación con la estructura que el destino tiene en los esquemas del despliegue.
    .DESCRIPTION
        pgschema valida el estado deseado de cada esquema en la base de planificación.
        De los demás esquemas solo simula las tablas que son destino de una clave
        foránea: una vista o una función SQL que lee una vista o una tabla de otro
        esquema falla con "relation ... does not exist". Con la estructura del destino
        copiada (sin datos, dueños ni permisos), esas referencias se resuelven contra lo
        que el destino tiene de verdad. Se repite después de aplicar cada esquema.

        Solo se copian los esquemas de pgschema.yaml (schemas y plan_seed_schemas): el
        despliegue no necesita leer lo que no administra. La copia es de apoyo: si
        pg_dump no puede leer un esquema de plan_seed_schemas, se avisa con la causa y
        se reintenta solo con los esquemas propios; si tampoco, se sigue con la base de
        planificación vacía.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Session)

    $conn    = Get-PgSchemaConnString -Session $Session
    $managed = [string[]]@($Session.Config.schemas | ForEach-Object { "$($_.name)" })
    $all     = Get-PgSchemaSeedSchema -Config $Session.Config

    # Primero con todo lo declarado; si un esquema ajeno no se puede leer, solo con los propios.
    $attempts = @(, $all)
    if ($all.Count -gt $managed.Count) { $attempts += , $managed }

    foreach ($schemas in $attempts) {
        $r = Invoke-PgSchemaDocker -Environment @{ PGPASSWORD = [string]$Session.Target.Password } -Arguments @(
            'exec', '-e', 'PGPASSWORD', $Session.Plan, 'sh', '-c', (Get-PgSchemaSeedScript -Conn $conn -Schemas $schemas))
        if ($r.ExitCode -eq 0) { return }

        $cause = ($r.Output -join "`n").Trim()
        if ($r.ExitCode -ne 3) {
            throw "No se pudo rehacer la base de planificación:`n$cause"
        }
        # Sin ningún esquema todavía en el destino no hay nada que copiar: no es un problema.
        if ($cause -match 'no matching schemas were found') { return }

        $hint = if ($cause -match 'server version mismatch|aborting because of server version') {
            ' plan_image debe ser de la misma versión mayor que el destino, o más nueva.'
        } else { '' }
        $next = if ($schemas.Count -gt $managed.Count) {
            "se reintenta solo con los esquemas del despliegue ($($managed -join ', '))."
        } else { 'se sigue con ella vacía.' }
        Write-Host "  Aviso: no se pudo copiar a la base de planificación la estructura de $($schemas -join ', ') en '$($Session.Target.Label)'; $next$hint" -ForegroundColor Yellow
        $cause -split "`n" | ForEach-Object { Write-Host "    $_" -ForegroundColor Yellow }
        Write-Host ''
    }
}

function Get-PgSchemaToolArgs {
    <#
    .SYNOPSIS
        Argumentos de pgschema para planificar o aplicar un esquema.
    .DESCRIPTION
        Con -SavePlan, plan guarda además el plan en JSON, con la huella del esquema.
        Con -FromPlan, apply ejecuta ese plan guardado en lugar de volver a planificar
        desde los archivos: aplica lo mismo que se mostró, y pgschema lo rechaza si el
        esquema cambió desde entonces.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]$Session,
        [Parameter(Mandatory)][ValidateSet('plan', 'apply')][string]$Action,
        [Parameter(Mandatory)]$SchemaEntry,
        [string[]]$ExtraArgs = @(),
        [switch]$SavePlan,
        [switch]$FromPlan
    )

    if ($SavePlan -and $Action -ne 'plan')  { throw '-SavePlan solo vale para plan.' }
    if ($FromPlan -and $Action -ne 'apply') { throw '-FromPlan solo vale para apply.' }

    $sslmode  = Get-PgSchemaSslMode -Session $Session
    $toolArgs = @($Action,
        '--host', $Session.TargetHost, '--port', $Session.TargetPort,
        '--db', $Session.Config.database, '--user', $Session.Target.User, '--sslmode', $sslmode,
        '--schema', $SchemaEntry.name)
    if ($FromPlan) {
        $toolArgs += '--plan', $script:PgSchemaPlanPath
    }
    else {
        $toolArgs += '--file', ($SchemaEntry.file -replace '\\', '/'),
            '--plan-host', $Session.Plan, '--plan-port', '5432', '--plan-db', 'plan',
            '--plan-user', 'postgres', '--plan-sslmode', 'disable'
    }
    if ($SavePlan) { $toolArgs += '--output-json', $script:PgSchemaPlanPath }
    return [string[]]($toolArgs + '--no-color' + $ExtraArgs)
}

# Ruta del plan dentro del contenedor de pgschema. En /tmp porque la imagen no corre como root.
$script:PgSchemaPlanPath = '/tmp/plan.json'

function Test-PgSchemaFingerprintMismatch {
    <#
    .SYNOPSIS
        $true si pgschema rechazó un plan guardado porque el esquema cambió después de planificar.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyCollection()][string[]]$Output)

    if (-not $Output) { return $false }
    return [bool](($Output -join "`n") -match 'fingerprint mismatch')
}

function Invoke-PgSchemaTool {
    <#
    .SYNOPSIS
        Corre una orden de pgschema (plan o apply) para un esquema, en su contenedor.
    .DESCRIPTION
        Si pgschema no logra abrir la conexión con el destino, repite la orden hasta
        -MaxAttempts veces antes de devolver el fallo.
        Con -PlanFile, plan deja en esa ruta del anfitrión el plan en JSON, y apply
        ejecuta el plan de esa ruta en lugar de volver a planificar.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Session,
        [Parameter(Mandatory)][ValidateSet('plan', 'apply')][string]$Action,
        [Parameter(Mandatory)]$SchemaEntry,
        [string[]]$ExtraArgs = @(),
        [string]$PlanFile,
        [ValidateRange(1, 10)][int]$MaxAttempts = 4,
        [ValidateRange(0, 120)][int]$RetryDelaySeconds = 5
    )

    $savePlan = [bool]$PlanFile -and $Action -eq 'plan'
    $fromPlan = [bool]$PlanFile -and $Action -eq 'apply'
    if ($fromPlan -and -not (Test-Path -LiteralPath $PlanFile)) {
        throw "No existe el plan guardado de '$($SchemaEntry.name)': $PlanFile"
    }
    $toolArgs = Get-PgSchemaToolArgs -Session $Session -Action $Action -SchemaEntry $SchemaEntry `
        -ExtraArgs $ExtraArgs -SavePlan:$savePlan -FromPlan:$fromPlan

    $environment = @{ PGPASSWORD = [string]$Session.Target.Password; PGSCHEMA_PLAN_PASSWORD = $Session.PlanPass }
    $rootCert    = if (-not $Session.Proxy) { $Session.Target.SslRootCert }
    $certArgs    = if ($rootCert) { @('-e', "PGSSLROOTCERT=$script:PgSchemaRootCertPath") } else { @() }
    for ($attempt = 1; ; $attempt++) {
        $create = Invoke-PgSchemaDocker -Environment $environment -Arguments (@(
            'create', '--network', $Session.Network, '--add-host', 'host.docker.internal:host-gateway',
            '-w', '/work', '-e', 'PGPASSWORD', '-e', 'PGSCHEMA_PLAN_PASSWORD') + $certArgs + @($Session.Config.image) + $toolArgs)
        if ($create.ExitCode -ne 0) { throw "No se pudo crear el contenedor de pgschema: $($create.Output -join ' ')" }
        $cid = $create.Output[-1]
        try {
            $cp = Invoke-PgSchemaDocker -Arguments @('cp', (Join-Path $Session.Stage '.'), "${cid}:/work")
            if ($cp.ExitCode -ne 0) { throw "No se pudieron copiar los archivos al contenedor de pgschema: $($cp.Output -join ' ')" }
            if ($rootCert) {
                $cp = Invoke-PgSchemaDocker -Arguments @('cp', $rootCert, "${cid}:$script:PgSchemaRootCertPath")
                if ($cp.ExitCode -ne 0) { throw "No se pudo copiar el certificado raíz al contenedor de pgschema: $($cp.Output -join ' ')" }
            }
            if ($fromPlan) {
                $cp = Invoke-PgSchemaDocker -Arguments @('cp', $PlanFile, "${cid}:$script:PgSchemaPlanPath")
                if ($cp.ExitCode -ne 0) { throw "No se pudo copiar el plan guardado al contenedor de pgschema: $($cp.Output -join ' ')" }
            }
            $result = Invoke-PgSchemaDocker -Arguments @('start', '-a', $cid)
            if ($savePlan -and $result.ExitCode -eq 0) {
                if (Test-Path -LiteralPath $PlanFile) { Remove-Item -LiteralPath $PlanFile -Force }
                $cp = Invoke-PgSchemaDocker -Arguments @('cp', "${cid}:$script:PgSchemaPlanPath", $PlanFile)
                if ($cp.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $PlanFile)) {
                    throw "No se pudo guardar el plan de '$($SchemaEntry.name)': $($cp.Output -join ' ')"
                }
            }
        }
        finally {
            Invoke-PgSchemaDocker -Arguments @('rm', '-f', $cid) | Out-Null
        }

        if ($result.ExitCode -eq 0 -or $attempt -ge $MaxAttempts -or
            -not (Test-PgSchemaConnectionError -Output $result.Output)) {
            return $result
        }
        Write-Host "  No se pudo abrir la conexión con el destino (intento $attempt de $MaxAttempts). Se repite en $RetryDelaySeconds s." -ForegroundColor Yellow
        Start-Sleep -Seconds $RetryDelaySeconds
    }
}

function Write-PgSchemaRiskyStep {
    <#
    .SYNOPSIS
        Muestra juntos los pasos de un plan que pueden perder datos o acceso.
    #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$Risky = @())

    if ($Risky.Count -eq 0) { return }
    Write-Host "  ─── Pasos que pueden perder datos o acceso: $($Risky.Count) ───" -ForegroundColor Red
    foreach ($x in $Risky) {
        Write-Host "  [$($x.Esquema)] $($x.Motivo): $($x.Sentencia)" -ForegroundColor Red
    }
    Write-Host ''
}

function Test-PgSchemaPlanEmpty {
    <#
    .SYNOPSIS
        $true si la salida de `pgschema plan` no propone ningún cambio.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyCollection()][AllowEmptyString()][string[]]$Output)
    return [bool](@($Output) -match '^\s*No changes detected')
}

function Get-PgSchemaMissingReference {
    <#
    .SYNOPSIS
        Objeto de otro esquema (esquema.objeto) cuya ausencia en el destino impidió planificar.
    .DESCRIPTION
        pgschema no puede planificar un esquema con una clave foránea hacia una tabla de
        otro esquema que todavía no existe en el destino. Devuelve esa tabla, o nada si
        la salida no corresponde a ese caso.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyCollection()][AllowEmptyString()][string[]]$Output)

    foreach ($line in @($Output)) {
        if ($line -match 'failed to stub ignored foreign key targets: ignored table (\S+) is referenced by a foreign key but does not exist') {
            return $Matches[1]
        }
        # Una vista o una función SQL que lee un objeto de otro esquema que aún no existe.
        if ($line -match 'failed to apply desired state: .*ERROR: relation "([^".]+\.[^"]+)" does not exist') {
            return $Matches[1]
        }
    }
}

function Get-PgSchemaMissingColumn {
    <#
    .SYNOPSIS
        Columna cuya ausencia impidió planificar un esquema.
    .DESCRIPTION
        Una vista o función SQL que lee una columna que otro esquema agrega en el mismo
        despliegue: en la base de planificación esa columna todavía no existe. El error no
        dice de qué esquema es la tabla, así que solo devuelve el nombre de la columna.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyCollection()][AllowEmptyString()][string[]]$Output)

    foreach ($line in @($Output)) {
        if ($line -match 'failed to apply desired state: .*ERROR: column (.+?) does not exist') {
            return $Matches[1].Trim('"')
        }
    }
}

function Get-PgSchemaRiskyStep {
    <#
    .SYNOPSIS
        Pasos de un plan que pueden perder datos o acceso, para que quien revisa los vea juntos.
    .DESCRIPTION
        No frena nada: el control es la revisión del DBA sobre el plan real. Esta lista
        solo le pone delante lo que no debe pasar inadvertido. Un renombrado aparece
        como DROP más ADD, porque así lo ejecuta pgschema.
    #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][AllowEmptyString()][string[]]$Output)

    $rules = [ordered]@{
        'borra un objeto'           = '^\s*DROP\s+(TABLE|SCHEMA|VIEW|MATERIALIZED\s+VIEW|SEQUENCE|TYPE|DOMAIN|FUNCTION|PROCEDURE|TRIGGER|POLICY|INDEX)\b'
        'borra una columna'         = '\bDROP\s+COLUMN\b'
        'borra una restricción'     = '\bDROP\s+CONSTRAINT\b'
        'cambia un tipo de columna' = '\bALTER\s+COLUMN\b.+\bTYPE\b'
        'quita permisos'            = '^\s*REVOKE\b'
        'borra filas'               = '^\s*(TRUNCATE|DELETE\s+FROM)\b'
    }
    # El cuerpo de una función o de un DO va entre marcas de dólar ($$ o $nombre$). Lo que
    # hay dentro es código que se guarda, no pasos del plan: no se evalúa.
    $bodyTag = $null
    foreach ($line in @($Output)) {
        $tags = @([regex]::Matches($line, '\$[A-Za-z_]*\$') | ForEach-Object Value)
        if ($bodyTag) {
            if ($tags -contains $bodyTag) { $bodyTag = $null }
            continue
        }
        if ($tags.Count -gt 0) {
            $first = $tags[0]
            if (@($tags | Where-Object { $_ -eq $first }).Count % 2 -eq 1) { $bodyTag = $first }
            continue
        }
        foreach ($why in $rules.Keys) {
            if ($line -match $rules[$why]) {
                [pscustomobject]@{ Motivo = $why; Sentencia = $line.Trim() }
                break
            }
        }
    }
}

function Get-PgSchemaColumnTypeChange {
    <#
    .SYNOPSIS
        Cambios de tipo de columna de un plan, con las vistas que el mismo plan borra antes.
    .DESCRIPTION
        Devuelve un objeto por cada `ALTER TABLE t ALTER COLUMN c TYPE ...`, con esquema,
        tabla y columna sin comillas. ViewsDropped lleva las vistas (esquema.vista) que
        el plan borra antes de ese paso: esas ya no estorban al cambio de tipo.
        No evalúa cuerpos de función entre marcas de dólar.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][AllowEmptyString()][string[]]$Output,
        [Parameter(Mandatory)][string]$Schema
    )

    $ident   = '(?:"(?:[^"]|"")+"|[A-Za-z_][\w$]*)'
    $name    = "(?<name>$ident(?:\.$ident)?)"
    $column  = "ALTER\s+COLUMN\s+(?<col>$ident)\s+(?:SET\s+DATA\s+)?TYPE\b"
    $unquote = { param($x) if ($x -match '^"(.*)"$') { $Matches[1] -replace '""', '"' } else { $x.ToLowerInvariant() } }
    $split   = {
        param($qualified)
        $parts = @([regex]::Matches($qualified, $ident) | ForEach-Object { & $unquote $_.Value })
        if ($parts.Count -ge 2) { @{ Schema = $parts[0]; Name = $parts[1] } } else { @{ Schema = $Schema; Name = $parts[0] } }
    }

    $dropped = @()
    $table   = $null
    $bodyTag = $null
    foreach ($line in @($Output)) {
        $tags = @([regex]::Matches($line, '\$[A-Za-z_]*\$') | ForEach-Object Value)
        if ($bodyTag) {
            if ($tags -contains $bodyTag) { $bodyTag = $null }
            continue
        }
        if ($tags.Count -gt 0) {
            $first = $tags[0]
            if (@($tags | Where-Object { $_ -eq $first }).Count % 2 -eq 1) { $bodyTag = $first }
            continue
        }

        if ($line -match "^\s*DROP\s+(?:MATERIALIZED\s+)?VIEW\s+(?:IF\s+EXISTS\s+)?$name") {
            $v = & $split $Matches['name']
            $dropped += "$($v.Schema).$($v.Name)"
            continue
        }
        # La tabla puede venir en la misma línea o en una anterior (ALTER TABLE t / ALTER COLUMN ...).
        if ($line -match "^\s*ALTER\s+TABLE\s+(?:IF\s+EXISTS\s+)?(?:ONLY\s+)?$name") {
            $table = & $split $Matches['name']
        }
        if ($table -and $line -match $column) {
            [pscustomobject]@{
                Schema       = $table.Schema
                Table        = $table.Name
                Column       = & $unquote $Matches['col']
                Sentencia    = $line.Trim()
                ViewsDropped = @($dropped)
            }
        }
        if ($line -match ';\s*$') { $table = $null }
    }
}

function Get-PgSchemaBlockedTypeChange {
    <#
    .SYNOPSIS
        Cambios de tipo del plan que PostgreSQL va a rechazar porque una vista usa la columna.
    .DESCRIPTION
        PostgreSQL no cambia el tipo de una columna que usa una vista o una regla
        (SQLSTATE 0A000), y pgschema no borra ni recrea esas vistas. Para cada cambio
        de tipo del plan consulta en el destino las vistas que dependen de la columna
        (pg_depend + pg_rewrite) y devuelve los que tienen alguna que el plan no borra antes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Session,
        [AllowEmptyCollection()][AllowEmptyString()][string[]]$Output,
        [Parameter(Mandatory)][string]$Schema
    )

    $changes = @(Get-PgSchemaColumnTypeChange -Output $Output -Schema $Schema)
    if ($changes.Count -eq 0) { return }

    $lit    = { param($x) "'" + ($x -replace "'", "''") + "'" }
    $values = ($changes | ForEach-Object { "($(& $lit $_.Schema), $(& $lit $_.Table), $(& $lit $_.Column))" } | Select-Object -Unique) -join ', '
    $sql = @"
SELECT DISTINCT c.s || chr(9) || c.t || chr(9) || c.col || chr(9) || vn.nspname || '.' || v.relname
FROM (VALUES $values) AS c(s, t, col)
JOIN pg_namespace tn ON tn.nspname = c.s
JOIN pg_class tb ON tb.relnamespace = tn.oid AND tb.relname = c.t
JOIN pg_attribute a ON a.attrelid = tb.oid AND a.attname = c.col AND NOT a.attisdropped
JOIN pg_depend d ON d.refclassid = 'pg_class'::regclass AND d.refobjid = tb.oid AND d.refobjsubid = a.attnum
                AND d.classid = 'pg_rewrite'::regclass
JOIN pg_rewrite r ON r.oid = d.objid
JOIN pg_class v ON v.oid = r.ev_class AND v.oid <> tb.oid
JOIN pg_namespace vn ON vn.oid = v.relnamespace
ORDER BY 1
"@
    $r = Invoke-PgSchemaSql -Session $Session -Sql $sql

    $views = @{}
    foreach ($row in @($r.Output | Where-Object { $_ -match "`t" })) {
        $s, $t, $c, $view = $row -split "`t", 4
        $key = "$s.$t.$c"
        if (-not $views.ContainsKey($key)) { $views[$key] = @() }
        $views[$key] += $view
    }
    foreach ($change in $changes) {
        $blocking = @($views["$($change.Schema).$($change.Table).$($change.Column)"] |
            Where-Object { $_ -and $_ -notin $change.ViewsDropped })
        if ($blocking.Count -gt 0) {
            [pscustomobject]@{
                Esquema   = $Schema
                Columna   = "$($change.Schema).$($change.Table).$($change.Column)"
                Vistas    = $blocking
                Sentencia = $change.Sentencia
            }
        }
    }
}

function Write-PgSchemaBlockedTypeChange {
    <#
    .SYNOPSIS
        Muestra los cambios de tipo que pgschema no puede aplicar por vistas dependientes.
    #>
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$Blocked = @())

    if ($Blocked.Count -eq 0) { return }
    Write-Host "  ─── Cambios de tipo que pgschema no puede aplicar: $($Blocked.Count) ───" -ForegroundColor Red
    foreach ($x in $Blocked) {
        Write-Host "  [$($x.Esquema)] $($x.Columna): la usan $($x.Vistas -join ', ')" -ForegroundColor Red
    }
    Write-Host '  PostgreSQL no cambia el tipo de una columna usada por una vista, y pgschema no borra ni' -ForegroundColor Red
    Write-Host '  recrea las vistas. Hay que hacerlo con un script aparte (vea "Límites conocidos" en el README).' -ForegroundColor Red
    Write-Host ''
}

function Lock-PgSchemaDeploy {
    <#
    .SYNOPSIS
        Toma el candado de despliegue de la base; falla si otro despliegue lo tiene.
    .DESCRIPTION
        Es un advisory lock de sesión: lo sostiene un psql en segundo plano dentro del
        contenedor de planificación y se suelta solo cuando la sesión termina, también
        si el cmdlet muere a mitad de camino. La sesión queda ociosa entre consultas
        cortas (no en un pg_sleep largo) para que el servidor note de inmediato que el
        cliente desapareció y libere el candado.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Session)

    $lines = @(
        "select pg_try_advisory_lock(hashtext('$($script:PgSchemaLockKey)')) as got \gset",
        '\setenv MACSS_LOCK :got',
        '\! echo $MACSS_LOCK > /tmp/lock.state',
        '\if :got',
        '\o /dev/null',
        'select 1 \watch 5',
        '\endif',
        ''
    )
    $local = Join-Path ([IO.Path]::GetTempPath()) "$($Session.Id)-lock.sql"
    [IO.File]::WriteAllText($local, ($lines -join "`n"))
    try {
        $cp = Invoke-PgSchemaDocker -Arguments @('cp', $local, "$($Session.Plan):/tmp/lock.sql")
    }
    finally { Remove-Item -LiteralPath $local -Force -ErrorAction SilentlyContinue }
    if ($cp.ExitCode -ne 0) { throw "No se pudo preparar el candado de despliegue: $($cp.Output -join ' ')" }

    $conn = Get-PgSchemaConnString -Session $Session
    $r = Invoke-PgSchemaDocker -Environment @{ PGPASSWORD = [string]$Session.Target.Password } -Arguments @(
        'exec', '-d', '-e', 'PGPASSWORD', $Session.Plan, 'sh', '-c',
        "psql '$conn' -X -v ON_ERROR_STOP=1 -f /tmp/lock.sql > /tmp/lock.log 2>&1")
    if ($r.ExitCode -ne 0) { throw "No se pudo tomar el candado de despliegue: $($r.Output -join ' ')" }

    foreach ($i in 1..30) {
        $state = Invoke-PgSchemaDocker -Arguments @('exec', $Session.Plan, 'cat', '/tmp/lock.state')
        if ($state.ExitCode -eq 0) {
            if (($state.Output -join '').Trim() -eq 't') { return }
            throw "Hay otro despliegue en curso sobre la base '$($Session.Config.database)' de '$($Session.Target.Label)'. Espere a que termine y vuelva a ejecutar."
        }
        Start-Sleep -Seconds 1
    }
    $log = (Invoke-PgSchemaDocker -Arguments @('exec', $Session.Plan, 'cat', '/tmp/lock.log')).Output -join "`n"
    throw "No se pudo tomar el candado de despliegue en 30 s:`n$log"
}

function Test-PgSchemaPostApply {
    <#
    .SYNOPSIS
        Comprobaciones tras aplicar que el replan no ve: índices inválidos y dueños.
    .OUTPUTS
        string[] con los problemas encontrados (vacío si todo está bien).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][string[]]$Schemas)

    $problems = @()
    $list = ($Schemas | ForEach-Object { "'" + ($_ -replace "'", "''") + "'" }) -join ','

    $sqlInvalid = "select n.nspname || '.' || c.relname from pg_index i join pg_class c on c.oid = i.indexrelid " +
                  "join pg_namespace n on n.oid = c.relnamespace where not i.indisvalid and n.nspname in ($list)"
    foreach ($ix in ((Invoke-PgSchemaSql -Session $Session -Sql $sqlInvalid).Output | Where-Object { $_ })) {
        $problems += "Índice inválido: $ix (un CREATE INDEX CONCURRENTLY falló a medias; hay que borrarlo y volver a aplicar)."
    }

    $owner = $Session.Config.owner_role
    if ($owner) {
        $sqlOwner = "select n.nspname || '.' || c.relname || ' (' || pg_get_userbyid(c.relowner) || ')' from pg_class c " +
                    "join pg_namespace n on n.oid = c.relnamespace where n.nspname in ($list) " +
                    "and c.relkind in ('r','p','v','m','S','f') and pg_get_userbyid(c.relowner) <> '$($owner -replace "'", "''")'"
        foreach ($o in ((Invoke-PgSchemaSql -Session $Session -Sql $sqlOwner).Output | Where-Object { $_ })) {
            $problems += "Objeto con otro dueño que '$owner': $o."
        }
    }
    return $problems
}
