# PgSchemaHelpers.Tests.ps1
# ADR 0019: lógica pura de Invoke-PgSchema. Sin Docker, sin gcloud, sin red.
# Cubre la lectura de pgschema.yaml, la resolución del destino desde el env file,
# la detección de plan vacío, la lista de pasos de riesgo y la cadena de conexión.

BeforeAll {
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    Import-Module powershell-yaml -ErrorAction Stop

    $script:digest = 'pgplex/pgschema@sha256:' + ('a' * 64)

    # Crea una carpeta temporal con los archivos de esquema y un pgschema.yaml con el texto dado.
    function New-PgSchemaFixture {
        param([string]$Yaml, [string[]]$Files = @('catalogo/main.sql', 'ventas/main.sql'))
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("pgs-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir | Out-Null
        foreach ($f in $Files) {
            $full = Join-Path $dir $f
            New-Item -ItemType Directory -Path (Split-Path $full) -Force | Out-Null
            Set-Content -LiteralPath $full -Value '-- vacío'
        }
        Set-Content -LiteralPath (Join-Path $dir 'pgschema.yaml') -Value $Yaml
        return $dir
    }

    function Read-ConfigIn {
        param([string]$Dir)
        Push-Location $Dir
        try { InModuleScope macss-devops { Read-PgSchemaConfig } }
        finally { Pop-Location }
    }

    $script:validYaml = @"
database: demo
image: $($script:digest)
schemas:
  - name: catalogo
    file: catalogo/main.sql
  - name: ventas
    file: ventas/main.sql
"@
}

AfterAll {
    Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'pgs-test-*' -Directory -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Read-PgSchemaConfig' {

    It 'lee una configuración válida y conserva el orden de los esquemas' {
        $dir = New-PgSchemaFixture -Yaml $script:validYaml
        $config = Read-ConfigIn $dir
        $config.database | Should -Be 'demo'
        @($config.schemas).Count | Should -Be 2
        @($config.schemas.name) | Should -Be @('catalogo', 'ventas')
    }

    It 'respeta un orden de dependencia distinto del alfabético' {
        $yaml = @"
database: demo
image: $($script:digest)
schemas:
  - name: zeta
    file: z/main.sql
  - name: alfa
    file: a/main.sql
  - name: medio
    file: m/main.sql
"@
        $dir = New-PgSchemaFixture -Yaml $yaml -Files @('z/main.sql', 'a/main.sql', 'm/main.sql')
        @((Read-ConfigIn $dir).schemas.name) | Should -Be @('zeta', 'alfa', 'medio')
    }

    It 'aplica las imágenes de planificación y de proxy por omisión' {
        $dir = New-PgSchemaFixture -Yaml $script:validYaml
        $config = Read-ConfigIn $dir
        $config.plan_image | Should -Be 'postgres:16'
        $config.proxy_image | Should -Match '^gcr\.io/cloud-sql-connectors/cloud-sql-proxy:'
    }

    It 'conserva plan_image y proxy_image cuando el archivo los declara' {
        $dir = New-PgSchemaFixture -Yaml ($script:validYaml + "`nplan_image: postgres:17`nproxy_image: ejemplo/proxy:1.0`n")
        $config = Read-ConfigIn $dir
        $config.plan_image | Should -Be 'postgres:17'
        $config.proxy_image | Should -Be 'ejemplo/proxy:1.0'
    }

    It 'falla si no existe pgschema.yaml' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("pgs-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir | Out-Null
        { Read-ConfigIn $dir } | Should -Throw "*No se encontró*pgschema.yaml*"
    }

    It "falla nombrando la clave obligatoria '<Key>' cuando falta" -ForEach @(
        @{ Key = 'database'; Yaml = "image: $($script:digest)`nschemas:`n  - name: a`n    file: catalogo/main.sql`n" }
        @{ Key = 'image'; Yaml = "database: demo`nschemas:`n  - name: a`n    file: catalogo/main.sql`n" }
    ) {
        $dir = New-PgSchemaFixture -Yaml $Yaml
        { Read-ConfigIn $dir } | Should -Throw "*no declara '$Key'*"
    }

    It 'rechaza una imagen con etiqueta en lugar de digest' {
        $yaml = $script:validYaml -replace '@sha256:[0-9a-f]{64}', ':1.0.0'
        $dir = New-PgSchemaFixture -Yaml $yaml
        { Read-ConfigIn $dir } | Should -Throw '*digest*'
    }

    It 'rechaza un digest que no tiene 64 caracteres hexadecimales' {
        $yaml = $script:validYaml -replace '@sha256:[0-9a-f]{64}', '@sha256:abc123'
        $dir = New-PgSchemaFixture -Yaml $yaml
        { Read-ConfigIn $dir } | Should -Throw '*digest*'
    }

    It 'falla si no hay lista de esquemas' {
        $dir = New-PgSchemaFixture -Yaml "database: demo`nimage: $($script:digest)`n"
        { Read-ConfigIn $dir } | Should -Throw "*schemas*"
    }

    It 'falla si un esquema no tiene name' {
        $dir = New-PgSchemaFixture -Yaml "database: demo`nimage: $($script:digest)`nschemas:`n  - file: catalogo/main.sql`n"
        { Read-ConfigIn $dir } | Should -Throw "*debe tener 'name'*"
    }

    It 'falla si un esquema no tiene file, nombrando el esquema' {
        $dir = New-PgSchemaFixture -Yaml "database: demo`nimage: $($script:digest)`nschemas:`n  - name: catalogo`n"
        { Read-ConfigIn $dir } | Should -Throw "*'catalogo'*no tiene 'file'*"
    }

    It 'falla si el archivo de un esquema no existe, nombrando esquema y ruta' {
        $dir = New-PgSchemaFixture -Yaml $script:validYaml -Files @('catalogo/main.sql')
        { Read-ConfigIn $dir } | Should -Throw "*'ventas'*ventas/main.sql*no existe*"
    }
}

Describe 'Resolve-PgSchemaTarget' {

    BeforeAll {
        function Resolve-Target {
            param([hashtable]$EnvVars, [switch]$Init)
            InModuleScope macss-devops -Parameters @{ V = $EnvVars; I = [bool]$Init } {
                param($V, $I)
                Resolve-PgSchemaTarget -EnvVars $V -EnvFile '.env.test' -Init:$I
            }
        }
    }

    Context 'modo directo' {
        It 'devuelve el destino con puerto por omisión 5432' {
            $t = Resolve-Target @{ PGHOST = 'db.ejemplo.test'; PGUSER = 'deploy'; PGPASSWORD = 'secreto' }
            $t.Kind | Should -Be 'direct'
            $t.Host | Should -Be 'db.ejemplo.test'
            $t.Port | Should -Be '5432'
            $t.User | Should -Be 'deploy'
            $t.Password | Should -Be 'secreto'
            $t.Iam | Should -BeFalse
            $t.Label | Should -Be 'db.ejemplo.test:5432'
        }

        It 'respeta PGPORT' {
            (Resolve-Target @{ PGHOST = 'db.ejemplo.test'; PGPORT = '5439'; PGUSER = 'u' }).Port | Should -Be '5439'
        }

        It "traduce '<Local>' al anfitrión de Docker pero conserva la etiqueta original" -ForEach @(
            @{ Local = 'localhost' }, @{ Local = '127.0.0.1' }, @{ Local = '::1' }
        ) {
            $t = Resolve-Target @{ PGHOST = $Local; PGPORT = '5439'; PGUSER = 'u' }
            $t.Host | Should -Be 'host.docker.internal'
            $t.Label | Should -Be "${Local}:5439"
        }

        It 'falla si no hay PGUSER' {
            { Resolve-Target @{ PGHOST = 'h' } } | Should -Throw "*no define PGUSER*"
        }

        It 'falla si no define ni CLOUDSQL_INSTANCE ni PGHOST' {
            { Resolve-Target @{ PGUSER = 'u' } } | Should -Throw '*CLOUDSQL_INSTANCE*PGHOST*'
        }
    }

    Context 'modo Cloud SQL' {
        BeforeAll {
            $script:cloud = @{
                CLOUDSQL_INSTANCE      = 'proyecto:region:instancia'
                DEPLOY_SERVICE_ACCOUNT = 'deploy@proyecto.iam.gserviceaccount.com'
                PGUSER                 = 'deploy@proyecto.iam'
            }
        }

        It 'devuelve un destino Cloud SQL con autenticación IAM y sin contraseña' {
            $t = Resolve-Target $script:cloud
            $t.Kind | Should -Be 'cloudsql'
            $t.Instance | Should -Be 'proyecto:region:instancia'
            $t.Label | Should -Be 'proyecto:region:instancia'
            $t.ServiceAccount | Should -Be 'deploy@proyecto.iam.gserviceaccount.com'
            $t.User | Should -Be 'deploy@proyecto.iam'
            $t.Iam | Should -BeTrue
            $t.Password | Should -BeNullOrEmpty
        }

        It 'falla si define CLOUDSQL_INSTANCE y PGHOST a la vez' {
            $e = $script:cloud.Clone(); $e['PGHOST'] = 'otro'
            { Resolve-Target $e } | Should -Throw '*CLOUDSQL_INSTANCE y PGHOST a la vez*'
        }

        It "rechaza una instancia mal formada '<Valor>'" -ForEach @(
            @{ Valor = 'solo-instancia' }, @{ Valor = 'proyecto:region' }, @{ Valor = 'a:b:c:d' }
        ) {
            $e = $script:cloud.Clone(); $e['CLOUDSQL_INSTANCE'] = $Valor
            { Resolve-Target $e } | Should -Throw '*<proyecto>:<region>:<instancia>*'
        }

        It 'falla si falta DEPLOY_SERVICE_ACCOUNT' {
            $e = $script:cloud.Clone(); $e.Remove('DEPLOY_SERVICE_ACCOUNT')
            { Resolve-Target $e } | Should -Throw '*DEPLOY_SERVICE_ACCOUNT*'
        }

        It 'falla si falta PGUSER' {
            $e = $script:cloud.Clone(); $e.Remove('PGUSER')
            { Resolve-Target $e } | Should -Throw '*PGUSER*'
        }
    }

    Context '-Init' {
        It 'usa PGINIT_USER y PGINIT_PASSWORD en modo directo' {
            $t = Resolve-Target -Init @{ PGHOST = 'h'; PGUSER = 'deploy'; PGINIT_USER = 'postgres'; PGINIT_PASSWORD = 'admin' }
            $t.User | Should -Be 'postgres'
            $t.Password | Should -Be 'admin'
        }

        It 'falla si falta PGINIT_USER aunque exista PGUSER' {
            { Resolve-Target -Init @{ PGHOST = 'h'; PGUSER = 'deploy'; PGINIT_PASSWORD = 'x' } } | Should -Throw '*PGINIT_USER*'
        }

        It 'falla si no hay PGINIT_PASSWORD ni PGINIT_PASSWORD_SECRET' {
            { Resolve-Target -Init @{ PGHOST = 'h'; PGINIT_USER = 'postgres' } } |
                Should -Throw '*PGINIT_PASSWORD*PGINIT_PASSWORD_SECRET*'
        }

        It 'rechaza un PGINIT_PASSWORD_SECRET con forma inválida sin llamar a gcloud' {
            $e = @{ PGHOST = 'h'; PGINIT_USER = 'postgres'; PGINIT_PASSWORD_SECRET = 'mi-secreto' }
            { Resolve-Target -Init $e } | Should -Throw '*projects/<proyecto>/secrets/<secreto>/versions/<n>*'
        }

        It 'en Cloud SQL entra como administrador con contraseña, sin IAM' {
            $e = @{
                CLOUDSQL_INSTANCE      = 'p:r:i'
                DEPLOY_SERVICE_ACCOUNT = 'deploy@p.iam.gserviceaccount.com'
                PGINIT_USER            = 'postgres'
                PGINIT_PASSWORD        = 'admin'
            }
            $t = Resolve-Target -Init $e
            $t.Kind | Should -Be 'cloudsql'
            $t.User | Should -Be 'postgres'
            $t.Iam | Should -BeFalse
            $t.Password | Should -Be 'admin'
        }
    }
}

Describe 'Test-PgSchemaPlanEmpty' {

    BeforeAll {
        function Test-Empty { param([string[]]$Lines) InModuleScope macss-devops -Parameters @{ L = $Lines } { param($L) Test-PgSchemaPlanEmpty -Output $L } }
    }

    It 'es verdadero cuando pgschema informa que no hay cambios' {
        Test-Empty @('No changes detected.') | Should -BeTrue
    }

    It 'tolera sangría y líneas previas' {
        Test-Empty @('Loading schema...', '   No changes detected for schema catalogo') | Should -BeTrue
    }

    It 'es falso cuando el plan propone cambios' {
        Test-Empty @('Plan: 1 to add.', '', 'CREATE TABLE t (id int);') | Should -BeFalse
    }

    It 'es falso con la salida vacía' {
        InModuleScope macss-devops { Test-PgSchemaPlanEmpty -Output @() } | Should -BeFalse
        InModuleScope macss-devops { Test-PgSchemaPlanEmpty -Output '' } | Should -BeFalse
    }

    It 'no toma como vacío un texto que menciona la frase dentro de una sentencia' {
        Test-Empty @('COMMENT ON TABLE t IS ''No changes detected''') | Should -BeFalse
    }
}

Describe 'Get-PgSchemaRiskyStep' {

    BeforeAll {
        function Get-Risky { param([string[]]$Lines) @(InModuleScope macss-devops -Parameters @{ L = $Lines } { param($L) Get-PgSchemaRiskyStep -Output $L }) }
    }

    It "reporta '<Motivo>' para: <Sql>" -ForEach @(
        @{ Motivo = 'borra un objeto'; Sql = 'DROP TABLE catalogo.producto;' }
        @{ Motivo = 'borra un objeto'; Sql = 'DROP TABLE IF EXISTS catalogo.producto;' }
        @{ Motivo = 'borra un objeto'; Sql = 'DROP SCHEMA viejo CASCADE;' }
        @{ Motivo = 'borra un objeto'; Sql = 'DROP VIEW v;' }
        @{ Motivo = 'borra un objeto'; Sql = 'DROP MATERIALIZED VIEW mv;' }
        @{ Motivo = 'borra un objeto'; Sql = 'DROP SEQUENCE s;' }
        @{ Motivo = 'borra un objeto'; Sql = 'DROP TYPE estado;' }
        @{ Motivo = 'borra un objeto'; Sql = 'DROP FUNCTION f();' }
        @{ Motivo = 'borra un objeto'; Sql = 'DROP INDEX idx_producto;' }
        @{ Motivo = 'borra una columna'; Sql = 'ALTER TABLE producto DROP COLUMN precio;' }
        @{ Motivo = 'borra una restricción'; Sql = 'ALTER TABLE producto DROP CONSTRAINT fk_cat;' }
        @{ Motivo = 'cambia un tipo de columna'; Sql = 'ALTER TABLE producto ALTER COLUMN precio TYPE numeric(12,2);' }
        @{ Motivo = 'quita permisos'; Sql = 'REVOKE SELECT ON producto FROM demo_app;' }
        @{ Motivo = 'borra filas'; Sql = 'TRUNCATE producto;' }
        @{ Motivo = 'borra filas'; Sql = 'DELETE FROM producto WHERE id = 1;' }
    ) {
        $r = Get-Risky @($Sql)
        $r.Count | Should -Be 1
        $r[0].Motivo | Should -Be $Motivo
        $r[0].Sentencia | Should -Be $Sql
    }

    It 'quita la sangría de la sentencia reportada' {
        (Get-Risky @('    DROP TABLE t;'))[0].Sentencia | Should -Be 'DROP TABLE t;'
    }

    It 'no reporta pasos que no pierden datos' {
        Get-Risky @(
            'CREATE TABLE t (id int);',
            'ALTER TABLE t ADD COLUMN nombre text;',
            'CREATE INDEX idx ON t (id);',
            'GRANT SELECT ON t TO demo_app;',
            '-- DROP TABLE comentado',
            ''
        ) | Should -BeNullOrEmpty
    }

    It 'reporta cada paso de riesgo, en orden, con una sola entrada por línea' {
        $r = Get-Risky @('ALTER TABLE t DROP COLUMN a;', 'CREATE INDEX i ON t (b);', 'DROP TABLE u;', 'REVOKE ALL ON u FROM x;')
        $r.Count | Should -Be 3
        $r.Motivo | Should -Be @('borra una columna', 'borra un objeto', 'quita permisos')
    }

    It 'acepta una salida vacía' {
        Get-Risky @() | Should -BeNullOrEmpty
        InModuleScope macss-devops { Get-PgSchemaRiskyStep -Output '' } | Should -BeNullOrEmpty
    }

    Context 'cuerpos de función entre marcas de dólar' {
        It 'no reporta un DELETE FROM ni un DROP TABLE dentro de un CREATE FUNCTION de varias líneas con $$' {
            $lines = @(
                'CREATE OR REPLACE FUNCTION limpiar()',
                'RETURNS void',
                'LANGUAGE plpgsql',
                'AS $$',
                'BEGIN',
                '    DELETE FROM sesion WHERE vence < now();',
                '    DROP TABLE IF EXISTS temporal;',
                '    TRUNCATE auditoria;',
                'END;',
                '$$;'
            )
            Get-Risky $lines | Should -BeNullOrEmpty
        }

        It 'no reporta sentencias dentro de un cuerpo entre $nombre$' {
            $lines = @(
                'CREATE FUNCTION f() RETURNS void AS $cuerpo$',
                'BEGIN',
                '    DELETE FROM t;',
                '    REVOKE ALL ON t FROM x;',
                'END;',
                '$cuerpo$ LANGUAGE plpgsql;'
            )
            Get-Risky $lines | Should -BeNullOrEmpty
        }

        It 'no reporta un cuerpo escrito en una sola línea' {
            Get-Risky @('CREATE FUNCTION f() RETURNS void AS $$ DELETE FROM t $$ LANGUAGE sql;') | Should -BeNullOrEmpty
        }

        It 'un cuerpo de DO no se evalúa' {
            Get-Risky @('DO $$', 'BEGIN', '  DELETE FROM t;', 'END', '$$;') | Should -BeNullOrEmpty
        }

        It 'sigue evaluando los pasos que vienen después del cuerpo' {
            $lines = @(
                'CREATE FUNCTION f() RETURNS void AS $$',
                '  DELETE FROM t;',
                '$$ LANGUAGE sql;',
                'DROP TABLE vieja;'
            )
            $r = Get-Risky $lines
            $r.Count | Should -Be 1
            $r[0].Sentencia | Should -Be 'DROP TABLE vieja;'
        }

        It 'sigue evaluando los pasos que vienen antes del cuerpo' {
            $lines = @(
                'DROP TABLE vieja;',
                'CREATE FUNCTION f() RETURNS void AS $$',
                '  DELETE FROM t;',
                '$$ LANGUAGE sql;'
            )
            (Get-Risky $lines).Sentencia | Should -Be @('DROP TABLE vieja;')
        }

        It 'evalúa por separado dos funciones consecutivas con un paso de riesgo entre ambas' {
            $lines = @(
                'CREATE FUNCTION a() RETURNS void AS $$', '  DELETE FROM t;', '$$ LANGUAGE sql;',
                'REVOKE ALL ON x FROM y;',
                'CREATE FUNCTION b() RETURNS void AS $$', '  DELETE FROM t;', '$$ LANGUAGE sql;'
            )
            $r = Get-Risky $lines
            $r.Count | Should -Be 1
            $r[0].Motivo | Should -Be 'quita permisos'
        }
    }
}

Describe 'Get-PgSchemaConnString' {

    BeforeAll {
        function Get-Conn {
            param($Proxy, [string]$HostName = 'macss-pgs-abc-target', [string]$Port = '5432')
            $session = @{
                Proxy      = $Proxy
                TargetHost = $HostName
                TargetPort = $Port
                Config     = @{ database = 'demo' }
                Target     = @{ User = 'deploy@proyecto.iam' }
            }
            InModuleScope macss-devops -Parameters @{ S = $session } { param($S) Get-PgSchemaConnString -Session $S }
        }
    }

    It 'por el proxy de Cloud SQL desactiva TLS (el proxy ya cifra el tramo)' {
        Get-Conn -Proxy 'macss-pgs-abc-target' | Should -Be 'host=macss-pgs-abc-target port=5432 dbname=demo user=deploy@proyecto.iam sslmode=disable connect_timeout=10'
    }

    It 'en modo directo deja que el servidor decida el TLS' {
        Get-Conn -Proxy $null -HostName 'db.ejemplo.test' -Port '5439' |
            Should -Be 'host=db.ejemplo.test port=5439 dbname=demo user=deploy@proyecto.iam sslmode=prefer connect_timeout=10'
    }
}

Describe 'Get-PgSchemaMissingReference' {

    BeforeAll {
        function Get-Missing { param([string[]]$Lines) InModuleScope macss-devops -Parameters @{ L = $Lines } { param($L) Get-PgSchemaMissingReference -Output $L } }
    }

    It 'devuelve la tabla de otro esquema que falta en el destino' {
        Get-Missing @('Error: failed to stub ignored foreign key targets: ignored table catalogo.producto is referenced by a foreign key but does not exist in the target database; add a stub CREATE TABLE') |
            Should -Be 'catalogo.producto'
    }

    It 'devuelve la vista de otro esquema que una vista lee y todavía no existe' {
        Get-Missing @('Error: failed to apply desired state: failed to apply schema SQL to temporary schema pgschema_tmp_1: ERROR: relation "avisos.v_estado" does not exist (SQLSTATE 42P01)') |
            Should -Be 'avisos.v_estado'
    }

    It 'no devuelve nada ante otro error del plan (por ejemplo, de sintaxis)' {
        Get-Missing @('Error: failed to apply desired state: ERROR: syntax error at or near "TABL" (SQLSTATE 42601)') | Should -BeNullOrEmpty
    }

    It 'no devuelve nada con un plan sin errores' {
        Get-Missing @('No changes detected.') | Should -BeNullOrEmpty
    }
}

Describe 'Test-PgSchemaConnectionError' {

    BeforeAll {
        function Test-ConnError { param([string[]]$Lines) InModuleScope macss-devops -Parameters @{ L = $Lines } { param($L) Test-PgSchemaConnectionError -Output $L } }
    }

    It 'reconoce el fallo al abrir la conexión con el destino' {
        Test-ConnError @('Error: failed to get current state from database: failed to ping database: failed to connect to `user=x database=y`: 172.28.0.3:5432: read: connection reset by peer') | Should -BeTrue
    }

    It 'reconoce el fallo al comprobar los roles referenciados' {
        Test-ConnError @('Error: connect to check referenced roles: failed to ping database: failed to connect to `user=x database=y`') | Should -BeTrue
    }

    It 'no trata como fallo de conexión un error de SQL' {
        Test-ConnError @('Error: failed to apply desired state: ERROR: syntax error at or near "TABL" (SQLSTATE 42601)') | Should -BeFalse
    }

    It 'no trata como fallo de conexión un corte a mitad de una sentencia' {
        Test-ConnError @('Error: failed to execute statement: unexpected EOF') | Should -BeFalse
    }

    It 'no trata como fallo de conexión una salida vacía' {
        Test-ConnError @() | Should -BeFalse
        Test-ConnError $null | Should -BeFalse
    }
}

Describe 'Test-PgSchemaFingerprintMismatch' {

    BeforeAll {
        function Test-Mismatch { param([string[]]$Lines) InModuleScope macss-devops -Parameters @{ L = $Lines } { param($L) Test-PgSchemaFingerprintMismatch -Output $L } }
    }

    It 'reconoce el rechazo de un plan guardado porque el esquema cambió' {
        Test-Mismatch @('Error: schema fingerprint mismatch - expected: 965b1131737c955e, actual: abc123') | Should -BeTrue
    }

    It 'no confunde otro error de apply' {
        Test-Mismatch @('Error: failed to execute statement: ERROR: cannot alter type of a column used by a view or rule (SQLSTATE 0A000)') | Should -BeFalse
    }

    It 'es falso con la salida vacía' {
        Test-Mismatch @() | Should -BeFalse
        Test-Mismatch $null | Should -BeFalse
    }
}

Describe 'Get-PgSchemaToolArgs' {

    BeforeAll {
        function Get-ToolArgs {
            param([string]$Action, [switch]$SavePlan, [switch]$FromPlan, [string[]]$ExtraArgs = @(), [string]$Proxy)
            InModuleScope macss-devops -Parameters @{ A = $Action; S = [bool]$SavePlan; F = [bool]$FromPlan; E = $ExtraArgs; P = $Proxy } {
                param($A, $S, $F, $E, $P)
                $session = @{
                    Plan = 'sesion-plan'; Proxy = $(if ($P) { $P } else { $null }); TargetHost = 'destino'; TargetPort = '5432'
                    Config = @{ database = 'demo' }; Target = @{ User = 'quien-despliega' }
                }
                Get-PgSchemaToolArgs -Session $session -Action $A -SchemaEntry @{ name = 'ventas'; file = 'ventas\main.sql' } -ExtraArgs $E -SavePlan:$S -FromPlan:$F
            }
        }
        function Get-ArgValue { param([string[]]$List, [string]$Name) $i = [array]::IndexOf($List, $Name); if ($i -ge 0) { $List[$i + 1] } }
    }

    It 'plan compara los archivos del esquema contra el destino, con la base de planificación' {
        $a = Get-ToolArgs -Action plan
        $a[0] | Should -Be 'plan'
        Get-ArgValue $a '--schema' | Should -Be 'ventas'
        Get-ArgValue $a '--file' | Should -Be 'ventas/main.sql'
        Get-ArgValue $a '--plan-host' | Should -Be 'sesion-plan'
        $a | Should -Not -Contain '--output-json'
        $a | Should -Not -Contain '--plan'
    }

    It 'plan con -SavePlan guarda además el plan en JSON' {
        $a = Get-ToolArgs -Action plan -SavePlan -ExtraArgs '--output-human', 'stdout'
        Get-ArgValue $a '--output-json' | Should -Be '/tmp/plan.json'
        Get-ArgValue $a '--output-human' | Should -Be 'stdout'
    }

    It 'apply con -FromPlan ejecuta el plan guardado y no vuelve a leer los archivos' {
        $a = Get-ToolArgs -Action apply -FromPlan -ExtraArgs '--auto-approve'
        $a[0] | Should -Be 'apply'
        Get-ArgValue $a '--plan' | Should -Be '/tmp/plan.json'
        Get-ArgValue $a '--schema' | Should -Be 'ventas'
        $a | Should -Not -Contain '--file'
        $a | Should -Not -Contain '--plan-host'
        $a | Should -Contain '--auto-approve'
    }

    It 'por el proxy de Cloud SQL desactiva TLS' {
        Get-ArgValue (Get-ToolArgs -Action plan -Proxy 'sesion-target') '--sslmode' | Should -Be 'disable'
        Get-ArgValue (Get-ToolArgs -Action plan) '--sslmode' | Should -Be 'prefer'
    }

    It 'rechaza -SavePlan en apply y -FromPlan en plan' {
        { Get-ToolArgs -Action apply -SavePlan } | Should -Throw '*-SavePlan*'
        { Get-ToolArgs -Action plan -FromPlan } | Should -Throw '*-FromPlan*'
    }
}

Describe 'Semilla de la base de planificación' {

    It 'copia solo los esquemas del despliegue' {
        InModuleScope macss-devops {
            Get-PgSchemaSeedSchema -Config @{ schemas = @(@{ name = 'catalogo' }, @{ name = 'ventas' }) }
        } | Should -Be @('catalogo', 'ventas')
    }

    It 'agrega plan_seed_schemas sin repetir' {
        InModuleScope macss-devops {
            Get-PgSchemaSeedSchema -Config @{ schemas = @(@{ name = 'catalogo' }, @{ name = 'ventas' }); plan_seed_schemas = @('compartido', 'ventas') }
        } | Should -Be @('catalogo', 'ventas', 'compartido')
    }

    It 'la orden de copia limita pg_dump a esos esquemas' {
        $script = InModuleScope macss-devops { Get-PgSchemaSeedScript -Conn 'host=h dbname=d' -Schemas 'catalogo', 'ventas' }
        $script | Should -Match 'pg_dump .*--schema=catalogo --schema=ventas '
        $script | Should -Match 'exit 3'
    }

    It 'la orden de copia incluye las extensiones del destino' {
        # Con --schema, pg_dump deja fuera CREATE EXTENSION. Sin la extensión en la base de
        # planificación, pgschema no puede validar un índice gin_trgm_ops o una columna citext.
        $script = InModuleScope macss-devops { Get-PgSchemaSeedScript -Conn 'host=h dbname=d' -Schemas 'catalogo' }
        $script | Should -Match "pg_dump .*--schema=catalogo --extension='\*' "
    }

    It 'rechaza un nombre de esquema que no es un identificador simple' {
        $dir = New-PgSchemaFixture -Yaml @"
database: demo
image: $script:digest
schemas:
  - name: catalogo
    file: catalogo/main.sql
plan_seed_schemas:
  - "x; rm -rf /"
"@
        { Read-ConfigIn $dir } | Should -Throw '*no es válido*'
    }
}

Describe 'New-PgSchemaSession limpia si falla al levantar' {

    It 'quita lo ya creado cuando no se obtiene el token de Cloud SQL' {
        InModuleScope macss-devops {
            Mock Get-Command { $true } -ParameterFilter { $Name -eq 'docker' }
            Mock Invoke-PgSchemaDocker { [pscustomobject]@{ Output = @('ok'); ExitCode = 0 } }
            Mock Get-PgSchemaAccessToken { throw 'No se pudo obtener un token' }
            $before = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'macss-pgs-*' | ForEach-Object Name)
            $src = Join-Path ([IO.Path]::GetTempPath()) ("pgs-src-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
            New-Item -ItemType Directory -Path $src | Out-Null
            $target = @{ Kind = 'cloudsql'; Host = $null; Port = $null; Instance = 'p:r:i'; ServiceAccount = 'sa@p.iam.gserviceaccount.com'; Iam = $true; Label = 'p:r:i'; User = 'u' }
            { New-PgSchemaSession -Config @{ plan_image = 'postgres:16'; proxy_image = 'proxy' } -Target $target -SourceDir $src } |
                Should -Throw '*token*'
            Should -Invoke Invoke-PgSchemaDocker -ParameterFilter { $Arguments[0] -eq 'network' -and $Arguments[1] -eq 'rm' } -Times 1 -Exactly
            Remove-Item $src -Recurse -Force
            $after = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'macss-pgs-*' | ForEach-Object Name)
            @($after | Where-Object { $_ -notin $before }) | Should -BeNullOrEmpty
        }
    }
}

Describe 'Get-PgSchemaColumnTypeChange' {

    BeforeAll {
        function Get-TypeChange { param([string[]]$Lines) InModuleScope macss-devops -Parameters @{ L = $Lines } { param($L) Get-PgSchemaColumnTypeChange -Output $L -Schema 'salud' } }
    }

    It 'devuelve esquema, tabla y columna de cada cambio de tipo' {
        $r = @(Get-TypeChange @('  ALTER TABLE cita ALTER COLUMN hora TYPE time(0);', '  ALTER TABLE cita ADD COLUMN nota text;', '  ALTER TABLE cita ALTER COLUMN fecha_creacion TYPE timestamptz(3);'))
        $r.Count | Should -Be 2
        $r[0].Schema | Should -Be 'salud'
        $r[0].Table | Should -Be 'cita'
        $r[0].Column | Should -Be 'hora'
        $r[1].Column | Should -Be 'fecha_creacion'
    }

    It 'respeta una tabla calificada y los nombres entre comillas' {
        $r = @(Get-TypeChange @('ALTER TABLE otro."Mi Tabla" ALTER COLUMN "Fecha" SET DATA TYPE date;'))
        $r[0].Schema | Should -Be 'otro'
        $r[0].Table | Should -Be 'Mi Tabla'
        $r[0].Column | Should -Be 'Fecha'
    }

    It 'reconoce la tabla en una línea anterior de la misma sentencia' {
        $r = @(Get-TypeChange @('ALTER TABLE cita', '    ALTER COLUMN hora TYPE time(0),', '    ALTER COLUMN fin TYPE time(0);', 'ALTER COLUMN suelta TYPE int;'))
        $r.Count | Should -Be 2
        $r.Column | Should -Be @('hora', 'fin')
    }

    It 'anota las vistas que el plan borra antes del cambio' {
        $r = @(Get-TypeChange @('DROP VIEW IF EXISTS v_cita;', 'ALTER TABLE cita ALTER COLUMN hora TYPE time(0);', 'DROP VIEW otro.v_despues;'))
        $r[0].ViewsDropped | Should -Be @('salud.v_cita')
    }

    It 'no evalúa el cuerpo de una función' {
        Get-TypeChange @('CREATE FUNCTION f() RETURNS void AS $$', 'ALTER TABLE cita ALTER COLUMN hora TYPE time(0);', '$$ LANGUAGE sql;') | Should -BeNullOrEmpty
    }

    It 'acepta una salida vacía' {
        Get-TypeChange @() | Should -BeNullOrEmpty
    }
}

Describe 'Get-PgSchemaBlockedTypeChange' {

    It 'devuelve los cambios con una vista dependiente que el plan no borra' {
        InModuleScope macss-devops {
            Mock Invoke-PgSchemaSql {
                [pscustomobject]@{ ExitCode = 0; Output = @(
                        "salud`tcita`thora`tsalud.v_cita"
                        "salud`tcita`thora`treporte.v_agenda"
                        "salud`tcita`tfin`tsalud.v_borrada") }
            }
            $plan = @(
                'DROP VIEW v_borrada;'
                'ALTER TABLE cita ALTER COLUMN hora TYPE time(0);'
                'ALTER TABLE cita ALTER COLUMN fin TYPE time(0);'
                'ALTER TABLE cita ALTER COLUMN libre TYPE time(0);')
            $r = @(Get-PgSchemaBlockedTypeChange -Session @{} -Output $plan -Schema 'salud')
            $r.Count | Should -Be 1
            $r[0].Columna | Should -Be 'salud.cita.hora'
            $r[0].Vistas | Should -Be @('salud.v_cita', 'reporte.v_agenda')
        }
    }

    It 'no consulta el destino si el plan no cambia ningún tipo' {
        InModuleScope macss-devops {
            Mock Invoke-PgSchemaSql { throw 'no debe llamarse' }
            Get-PgSchemaBlockedTypeChange -Session @{} -Output @('CREATE TABLE t (id int);') -Schema 'salud' | Should -BeNullOrEmpty
            Should -Invoke Invoke-PgSchemaSql -Times 0 -Exactly
        }
    }

    It 'escapa las comillas simples en los nombres que van a la consulta' {
        InModuleScope macss-devops {
            Mock Invoke-PgSchemaSql { [pscustomobject]@{ ExitCode = 0; Output = @() } }
            Get-PgSchemaBlockedTypeChange -Session @{} -Output @('ALTER TABLE "o''dd" ALTER COLUMN c TYPE int;') -Schema 'salud' | Should -BeNullOrEmpty
            Should -Invoke Invoke-PgSchemaSql -ParameterFilter { $Sql -match "'o''dd'" } -Times 1 -Exactly
        }
    }
}

Describe 'Variables del script de inicialización' {

    BeforeAll {
        function Get-InitVar { param($Config, $EnvVars) InModuleScope macss-devops -Parameters @{ C = $Config; E = $EnvVars } { param($C, $E) @(Get-PgSchemaInitVariable -Config $C -EnvVars $E) } }
        $script:cfg = @{ init_vars = @{ deploy = 'PGUSER'; deploy_password = 'PGPASSWORD'; app_password = 'PGINIT_APP_PASSWORD' } }
    }

    It 'cada variable viaja en una variable de entorno propia' {
        $v = Get-InitVar $script:cfg @{ PGUSER = 'quien'; PGPASSWORD = 'S3creto' }
        ($v | Where-Object Name -eq 'deploy').EnvName | Should -Be 'MACSS_INIT_DEPLOY'
        ($v | Where-Object Name -eq 'deploy_password').Value | Should -Be 'S3creto'
    }

    It 'no devuelve las que el ambiente no define' {
        (Get-InitVar $script:cfg @{ PGUSER = 'quien' }).Name | Should -Be @('deploy')
    }

    It 'marca como secretas las contraseñas y no el nombre del rol' {
        $v = Get-InitVar $script:cfg @{ PGUSER = 'quien'; PGPASSWORD = 'S3creto' }
        ($v | Where-Object Name -eq 'deploy').Secret | Should -BeFalse
        ($v | Where-Object Name -eq 'deploy_password').Secret | Should -BeTrue
    }

    It 'rechaza un nombre de variable que no es un identificador' {
        { Get-InitVar @{ init_vars = @{ 'x y' = 'PGUSER' } } @{ PGUSER = 'q' } } | Should -Throw '*no es un nombre de variable*'
    }

    It 'el envoltorio lee las variables con \getenv y no contiene valores' {
        $text = InModuleScope macss-devops {
            $vars = @([pscustomobject]@{ Name = 'deploy_password'; EnvName = 'MACSS_INIT_DEPLOY_PASSWORD'; Value = 'S3creto' })
            Get-PgSchemaBootstrapScript -Variables $vars -ScriptPath '/tmp/init.sql' -Rollback
        }
        $text | Should -Match '\\getenv deploy_password MACSS_INIT_DEPLOY_PASSWORD'
        $text | Should -Not -Match 'S3creto'
        $text | Should -Match '(?s)BEGIN;.*\\i /tmp/init\.sql.*ROLLBACK;'
        $text | Should -Not -Match 'COMMIT'
    }

    It 'sin -Rollback el envoltorio confirma' {
        InModuleScope macss-devops { Get-PgSchemaBootstrapScript -ScriptPath '/tmp/init.sql' } | Should -Match '(?s)BEGIN;.*COMMIT;'
    }

    It 'psql recibe los secretos por el entorno y no en sus argumentos' {
        InModuleScope macss-devops {
            Mock Invoke-PgSchemaDocker { [pscustomobject]@{ Output = @(); ExitCode = 0 } }
            $session = @{ Plan = 'p'; Proxy = $null; TargetHost = 'h'; TargetPort = '5432'; Config = @{ database = 'd' }; Target = @{ User = 'u'; Password = 'clave-admin'; Label = 'h' } }
            Invoke-PgSchemaSql -Session $session -File '/tmp/bootstrap.sql' -Environment @{ MACSS_INIT_APP_PASSWORD = 'S3creto-App-123' } -Echo | Out-Null
            Should -Invoke Invoke-PgSchemaDocker -Times 1 -Exactly -ParameterFilter {
                ($Arguments -join ' ') -notmatch 'S3creto-App-123|clave-admin' -and
                ($Arguments -join ' ') -match '-e MACSS_INIT_APP_PASSWORD ' -and
                $Environment['MACSS_INIT_APP_PASSWORD'] -eq 'S3creto-App-123' -and
                $Arguments -contains '-e'
            }
        }
    }

    It 'la salida no muestra los valores secretos' {
        InModuleScope macss-devops {
            Hide-PgSchemaSecret -Line "ALTER ROLE x PASSWORD 'a''b';" -Secrets @("a'b")
        } | Should -Be "ALTER ROLE x PASSWORD '***';"
    }
}

Describe 'Get-PgSchemaInitScriptProblem' {

    BeforeAll {
        function Get-Problem { param([string[]]$Lines) InModuleScope macss-devops -Parameters @{ L = $Lines } { param($L) @(Get-PgSchemaInitScriptProblem -Lines $L) } }
    }

    It 'acepta un script sin control de transacciones, con un DO que usa BEGIN y END' {
        Get-Problem @('CREATE ROLE x;', 'DO $$', 'BEGIN', '  PERFORM 1;', 'END $$;', '-- COMMIT de mentira') | Should -BeNullOrEmpty
    }

    It 'rechaza <Line>' -ForEach @(
        @{ Line = 'BEGIN;' }, @{ Line = 'COMMIT;' }, @{ Line = '  start transaction;' }, @{ Line = 'ROLLBACK;' }, @{ Line = 'END TRANSACTION;' }
    ) {
        Get-Problem @('CREATE ROLE x;', $Line) | Should -Match 'línea 2: control de transacciones'
    }

    It 'rechaza un cambio de conexión' {
        Get-Problem @('\connect otra') | Should -Match 'cambia de conexión'
    }
}

Describe 'PGSSLMODE (conexión directa)' {

    BeforeAll {
        function Resolve-Direct { param([hashtable]$Extra = @{}) InModuleScope macss-devops -Parameters @{ X = $Extra } { param($X) Resolve-PgSchemaTarget -EnvVars (@{ PGHOST = 'db.ejemplo.test'; PGUSER = 'u'; PGPASSWORD = 'x' } + $X) -EnvFile '.env' } }
        function Get-ConnFor { param($Target, $Proxy) InModuleScope macss-devops -Parameters @{ T = $Target; P = $Proxy } { param($T, $P) Get-PgSchemaConnString -Session @{ Proxy = $P; TargetHost = 'h'; TargetPort = '5432'; Config = @{ database = 'demo' }; Target = $T } } }
        $script:cert = Join-Path ([IO.Path]::GetTempPath()) ("pgs-root-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.crt')
        Set-Content -LiteralPath $script:cert -Value 'certificado de prueba'
    }
    AfterAll { Remove-Item -LiteralPath $script:cert -Force -ErrorAction SilentlyContinue }

    It 'sin PGSSLMODE usa prefer' {
        (Resolve-Direct).SslMode | Should -Be 'prefer'
    }

    It 'respeta PGSSLMODE en la cadena de conexión y en pgschema' {
        $t = Resolve-Direct @{ PGSSLMODE = 'require' }
        Get-ConnFor $t $null | Should -Match 'sslmode=require '
        $toolArgs = InModuleScope macss-devops -Parameters @{ T = $t } {
            param($T)
            Get-PgSchemaToolArgs -Session @{ Plan = 'p'; Proxy = $null; TargetHost = 'h'; TargetPort = '5432'; Config = @{ database = 'd' }; Target = $T } -Action plan -SchemaEntry @{ name = 'a'; file = 'a.sql' }
        }
        $toolArgs[[array]::IndexOf($toolArgs, '--sslmode') + 1] | Should -Be 'require'
    }

    It 'rechaza un valor que no existe' {
        { Resolve-Direct @{ PGSSLMODE = 'seguro' } } | Should -Throw '*no es válido*'
    }

    It 'verify-full exige PGSSLROOTCERT' {
        { Resolve-Direct @{ PGSSLMODE = 'verify-full' } } | Should -Throw '*necesita PGSSLROOTCERT*'
    }

    It 'rechaza un PGSSLROOTCERT que no existe' {
        { Resolve-Direct @{ PGSSLMODE = 'verify-full'; PGSSLROOTCERT = 'no/existe.crt' } } | Should -Throw '*no existe*'
    }

    It 'con certificado raíz, la cadena apunta a su copia en el contenedor' {
        $t = Resolve-Direct @{ PGSSLMODE = 'verify-full'; PGSSLROOTCERT = $script:cert }
        Get-ConnFor $t $null | Should -Match 'sslmode=verify-full connect_timeout=10 sslrootcert=/tmp/macss-root\.crt$'
    }

    It 'por el proxy de Cloud SQL sigue en disable aunque el destino traiga otro modo' {
        Get-ConnFor @{ User = 'u'; SslMode = 'verify-full'; SslRootCert = $script:cert } 'proxy' | Should -Match 'sslmode=disable connect_timeout=10$'
    }
}

Describe 'Get-PgSchemaMissingColumn' {

    BeforeAll {
        function Get-MissingColumn { param([string[]]$Lines) InModuleScope macss-devops -Parameters @{ L = $Lines } { param($L) Get-PgSchemaMissingColumn -Output $L } }
    }

    It 'devuelve la columna que falta' {
        Get-MissingColumn @('Error: failed to apply desired state: failed to apply schema SQL to temporary schema x: ERROR: column "email" does not exist (SQLSTATE 42703)') | Should -Be 'email'
    }

    It 'devuelve la columna calificada por un alias' {
        Get-MissingColumn @('Error: failed to apply desired state: x: ERROR: column c.marca does not exist (SQLSTATE 42703)') | Should -Be 'c.marca'
    }

    It 'no devuelve nada ante otro error o un plan correcto' {
        Get-MissingColumn @('Error: failed to apply desired state: ERROR: syntax error at or near "TABL" (SQLSTATE 42601)') | Should -BeNullOrEmpty
        Get-MissingColumn @('No changes detected.') | Should -BeNullOrEmpty
    }
}
