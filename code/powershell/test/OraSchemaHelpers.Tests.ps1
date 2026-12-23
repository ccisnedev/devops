# OraSchemaHelpers.Tests.ps1
# ADR 0025: la lectura del repositorio y la comparación de Invoke-OraSchema son funciones
# puras. Aquí se prueban sin base de datos; el ciclo completo contra un Oracle real está
# en InvokeOraSchema.container.test.ps1.

BeforeAll {
    Get-Module 'macss-devops' -All | Remove-Module -Force
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force

    # Modelo deseado a partir de archivos en memoria: @{ 'ruta' = 'texto' }.
    function New-Desired([hashtable]$Files, [string]$Schema = 'APP') {
        InModuleScope macss-devops -Parameters @{ Files = $Files; Schema = $Schema } {
            $model = New-OraSchemaModel
            foreach ($f in ($Files.Keys | Sort-Object)) { Add-OraSchemaFile -Model $model -Text $Files[$f] -File $f -Schema $Schema }
            $model
        }
    }
    # Modelo del servidor a partir de filas como las devuelve el diccionario.
    function New-Actual([hashtable]$Rows, [string]$Schema = 'APP') {
        InModuleScope macss-devops -Parameters @{ Rows = $Rows; Schema = $Schema } {
            $all = @{ Source = (New-OraSchemaMap) }
            foreach ($k in 'Objects', 'Tables', 'Columns', 'Constraints', 'ConsColumns', 'References', 'Indexes', 'IndColumns', 'IndExprs', 'Sequences', 'Views', 'Synonyms', 'Triggers', 'Comments') { $all[$k] = @() }
            foreach ($k in $Rows.Keys) {
                if ($k -eq 'Source') { foreach ($s in $Rows.Source.Keys) { $all.Source[$s] = $Rows.Source[$s] } }
                else { $all[$k] = $Rows[$k] }
            }
            ConvertTo-OraSchemaActual -Rows $all -Schema $Schema
        }
    }
    function Get-Plan($Desired, $Actual, [string]$Schema = 'APP', [switch]$KeepExtra) {
        InModuleScope macss-devops -Parameters @{ D = $Desired; A = $Actual; Schema = $Schema; Keep = [bool]$KeepExtra } {
            Compare-OraSchemaModel -Desired $D -Actual $A -Schema $Schema -KeepExtra:$Keep
        }
    }
    # Fila de ALL_TAB_COLUMNS: tabla, columna, tipo, dueño, largo, largo en caracteres, B/C, precisión, escala, nulable, default.
    function Col($Table, $Name, $Type, $Length = $null, $Precision = $null, $Scale = $null, $Nullable = 'Y', $Default = $null) {
        , @($Table, $Name, $Type, $null, $Length, $Length, 'B', $Precision, $Scale, $Nullable, $Default)
    }

    $script:clienteSql = @'
CREATE TABLE "APP"."CLIENTE"
   (	"ID" NUMBER(18,0) NOT NULL ENABLE,
	"NOMBRE" VARCHAR2(60) NOT NULL ENABLE,
	"ESTADO" VARCHAR2(1) DEFAULT 'A',
	 CONSTRAINT "PK_CLIENTE" PRIMARY KEY ("ID")
  USING INDEX  ENABLE,
	 CONSTRAINT "CK_CLIENTE_ESTADO" CHECK (ESTADO IN ('A', 'I')) ENABLE
   ) ;

CREATE INDEX "APP"."IX_CLIENTE_NOMBRE" ON "APP"."CLIENTE" ("NOMBRE")
  ;

COMMENT ON TABLE "APP"."CLIENTE" IS 'Clientes; con punto y coma';
'@
    $script:clienteRows = @{
        Tables      = @(, @('CLIENTE'))
        Columns     = @((Col CLIENTE ID NUMBER 22 18 0 'N'), (Col CLIENTE NOMBRE VARCHAR2 60 $null $null 'N'), (Col CLIENTE ESTADO VARCHAR2 1 $null $null 'Y' "'A' "))
        Constraints = @(
            , @('PK_CLIENTE', 'P', 'CLIENTE', $null, 'ENABLED', 'USER NAME', 'PK_CLIENTE', $null)
            , @('CK_CLIENTE_ESTADO', 'C', 'CLIENTE', "ESTADO IN ('A', 'I')", 'ENABLED', 'USER NAME', $null, $null)
            , @('SYS_C001', 'C', 'CLIENTE', '"ID" IS NOT NULL', 'ENABLED', 'GENERATED NAME', $null, $null)
        )
        ConsColumns = @(@('PK_CLIENTE', 'ID'), @('CK_CLIENTE_ESTADO', 'ESTADO'), @('SYS_C001', 'ID'))
        Indexes     = @(@('PK_CLIENTE', 'CLIENTE', 'UNIQUE', 'NORMAL'), @('IX_CLIENTE_NOMBRE', 'CLIENTE', 'NONUNIQUE', 'NORMAL'))
        IndColumns  = @(@('PK_CLIENTE', 1, 'ID', 'ASC'), @('IX_CLIENTE_NOMBRE', 1, 'NOMBRE', 'ASC'))
        Comments    = @(, @('CLIENTE', $null, 'Clientes; con punto y coma'))
    }
}

Describe 'Invoke-OraSchema: partir un archivo en sentencias' {

    It 'un punto y coma dentro de una cadena o de un comentario no parte la sentencia' {
        $r = InModuleScope macss-devops { Split-OraSchemaStatement -Text "COMMENT ON TABLE t IS 'a; b';`n-- nota; suelta`nCREATE INDEX i ON t (a /* x; y */);" }
        $r.Count | Should -Be 2
        $r[0] | Should -Be "COMMENT ON TABLE t IS 'a; b'"
        $r[1] | Should -Match '^CREATE INDEX'
    }

    It 'un objeto PL/SQL termina en la ÚLTIMA línea con solo "/"' {
        $d = New-Desired @{ 'f.sql' = "CREATE OR REPLACE FUNCTION `"APP`".`"F`" RETURN NUMBER IS`nBEGIN`n  RETURN 10`n/`n2;`nEND;`n/`n" }
        $d.Problems.Count | Should -Be 0
        $d.Code['FUNCTION|F'].Sql | Should -Match 'RETURN 10\n/\n2;\nEND;$'
    }

    It 'dos objetos PL/SQL en un archivo es un problema, no un despliegue a medias' {
        $d = New-Desired @{ 'p.sql' = "CREATE OR REPLACE PACKAGE p IS END;`n/`nCREATE OR REPLACE PACKAGE BODY p IS END;`n/`n" }
        $d.Problems | Should -Match 'más de un objeto PL/SQL'
    }

    It 'una sentencia que no se interpreta es un problema' {
        (New-Desired @{ 'x.sql' = 'DROP TABLE cliente;' }).Problems | Should -Match 'sentencia que no se interpreta'
    }

    It 'un archivo que declara otro esquema es un problema' {
        (New-Desired @{ 'x.sql' = 'CREATE SEQUENCE "OTRO"."S" INCREMENT BY 1;' }).Problems | Should -Match "declara el esquema 'OTRO'"
    }

    It 'el mismo objeto en dos archivos es un problema' {
        (New-Desired @{ 'a.sql' = 'CREATE SEQUENCE s1;'; 'b.sql' = 'CREATE SEQUENCE "APP"."S1";' }).Problems | Should -Match 'ya está declarado en a.sql'
    }
}

Describe 'Invoke-OraSchema: leer un CREATE TABLE' {

    It 'lee columnas, tipo, valor por omisión, NOT NULL y constraints' {
        $t = (New-Desired @{ 'cliente.sql' = $script:clienteSql }).Tables['CLIENTE']
        @($t.Columns.Name) | Should -Be @('ID', 'NOMBRE', 'ESTADO')
        $t.ColumnMap['ID'].NotNull | Should -BeTrue
        $t.ColumnMap['ID'].InPrimaryKey | Should -BeTrue
        $t.ColumnMap['ESTADO'].Default | Should -Be "'A'"
        $t.ColumnMap['ESTADO'].NotNull | Should -BeFalse
        @($t.Constraints.Key) | Should -Be @('P:ID', "C:ESTADOIN('A','I')")
    }

    It 'una cláusula de columna que no interpreta queda como problema' {
        (New-Desired @{ 't.sql' = 'CREATE TABLE t ("A" NUMBER PRIMARY KEY);' }).Problems | Should -Match 'cláusula que no se interpreta'
    }

    It '<A> y <B> son el mismo tipo' -ForEach @(
        @{ A = 'NUMBER(18)'; B = 'NUMBER(18,0)' }
        @{ A = 'INTEGER'; B = 'NUMBER(*,0)' }
        @{ A = 'varchar2(10 byte)'; B = 'VARCHAR2(10)' }
        @{ A = 'TIMESTAMP (6)'; B = 'TIMESTAMP(6)' }
        @{ A = 'VARCHAR(5)'; B = 'VARCHAR2(5)' }
    ) {
        InModuleScope macss-devops -Parameters @{ A = $A; B = $B } {
            (ConvertTo-OraSchemaTypeKey -Type $A) | Should -Be (ConvertTo-OraSchemaTypeKey -Type $B)
        }
    }

    It 'VARCHAR2(10) y VARCHAR2(10 CHAR) son tipos distintos' {
        InModuleScope macss-devops { (ConvertTo-OraSchemaTypeKey -Type 'VARCHAR2(10)') | Should -Not -Be (ConvertTo-OraSchemaTypeKey -Type 'VARCHAR2(10 CHAR)') }
    }
}

Describe 'Invoke-OraSchema: comparar el código' {

    It 'el cuerpo del archivo y el de la fuente guardada coinciden aunque cambie la cabecera' {
        InModuleScope macss-devops {
            $file = Get-OraSchemaSourceBody -Text "CREATE OR REPLACE PACKAGE BODY `"APP`".`"PKG_X`" IS  `n  x NUMBER;`nEND;"
            $stored = Get-OraSchemaSourceBody -Stored -Text "package body pkg_x IS`r`n  x NUMBER;   `r`nEND;`r`n"
            $file | Should -Be $stored
        }
    }

    It 'sin cambios en el código no hay pasos' {
        $d = New-Desired @{ 'f.sql' = "create or replace function f return number is begin return 1; end;`n/`n" }
        $a = New-Actual @{ Source = @{ 'FUNCTION|F' = "function f return number is begin return 1; end;`n" }; Objects = @(, @('FUNCTION', 'F', 'VALID')) }
        (Get-Plan $d $a).Steps.Count | Should -Be 0
    }

    It 'un cuerpo distinto reemplaza el objeto completo con el SQL del archivo' {
        $d = New-Desired @{ 'f.sql' = "create or replace function f return number is begin return 2; end;`n/`n" }
        $a = New-Actual @{ Source = @{ 'FUNCTION|F' = "function f return number is begin return 1; end;`n" } }
        $step = (Get-Plan $d $a).Steps
        $step.Action | Should -Be 'reemplazar'
        $step.Sql | Should -Be 'create or replace function f return number is begin return 2; end;'
    }

    It 'un trigger que el repositorio declara deshabilitado se deshabilita después de crearlo' {
        $d = New-Desired @{ 't.sql' = "CREATE OR REPLACE TRIGGER `"APP`".`"TR`" BEFORE INSERT ON c BEGIN NULL; END;`n/`nALTER TRIGGER `"APP`".`"TR`" DISABLE;`n" }
        $steps = (Get-Plan $d (New-Actual @{})).Steps
        @($steps.Action) | Should -Be @('crear', 'deshabilitar')
    }
}

Describe 'Invoke-OraSchema: comparar tablas' {

    It 'la tabla importada y su diccionario no dan diferencias' {
        $plan = Get-Plan (New-Desired @{ 'cliente.sql' = $script:clienteSql }) (New-Actual $script:clienteRows)
        $plan.Steps.Count | Should -Be 0
        $plan.Manual.Count | Should -Be 0
        $plan.Extra.Count | Should -Be 0
    }

    It 'una tabla que no existe se crea con su sentencia, y su índice sin marca de riesgo' {
        $steps = (Get-Plan (New-Desired @{ 'cliente.sql' = $script:clienteSql }) (New-Actual @{})).Steps
        @($steps | ForEach-Object { "$($_.Action) $($_.Kind)" }) | Should -Be @('crear TABLE', 'crear INDEX', 'comentar COMMENT')
        ($steps | Where-Object Kind -EQ 'INDEX').Risk | Should -BeNullOrEmpty
    }

    It 'una columna nueva genera ALTER TABLE ADD con la definición del archivo' {
        $sql = $script:clienteSql.Replace("DEFAULT 'A',", "DEFAULT 'A',`n`t`"CORREO`" VARCHAR2(120),")
        $step = (Get-Plan (New-Desired @{ 'cliente.sql' = $sql }) (New-Actual $script:clienteRows)).Steps
        $step.Sql | Should -Be 'ALTER TABLE "APP"."CLIENTE" ADD ("CORREO" VARCHAR2(120))'
        $step.Risk | Should -BeNullOrEmpty
    }

    It 'una columna nueva NOT NULL sin DEFAULT es un paso de riesgo' {
        $sql = $script:clienteSql.Replace("DEFAULT 'A',", "DEFAULT 'A',`n`t`"CORREO`" VARCHAR2(120) NOT NULL ENABLE,")
        (Get-Plan (New-Desired @{ 'cliente.sql' = $sql }) (New-Actual $script:clienteRows)).Steps.Risk | Should -Match 'NOT NULL sin DEFAULT'
    }

    It 'un cambio de tipo genera MODIFY solo con lo que cambia, marcado de riesgo' {
        $sql = $script:clienteSql.Replace('VARCHAR2(60)', 'VARCHAR2(200)')
        $step = (Get-Plan (New-Desired @{ 'cliente.sql' = $sql }) (New-Actual $script:clienteRows)).Steps
        $step.Sql | Should -Be 'ALTER TABLE "APP"."CLIENTE" MODIFY ("NOMBRE" VARCHAR2(200))'
        $step.Risk | Should -Match 'cambia el tipo'
    }

    It 'quitar el DEFAULT del archivo genera DEFAULT NULL' {
        $sql = $script:clienteSql.Replace(" DEFAULT 'A'", '')
        (Get-Plan (New-Desired @{ 'cliente.sql' = $sql }) (New-Actual $script:clienteRows)).Steps.Sql | Should -Be 'ALTER TABLE "APP"."CLIENTE" MODIFY ("ESTADO" DEFAULT NULL)'
    }

    It 'una columna que se quita del archivo se borra, después del constraint que la usa' {
        $sql = ($script:clienteSql -replace '(?m)^\s*"ESTADO"[^\n]*\n', '') -replace '(?s),\s*CONSTRAINT "CK_CLIENTE_ESTADO".*?ENABLE', ''
        $plan = Get-Plan (New-Desired @{ 'cliente.sql' = $sql }) (New-Actual $script:clienteRows)
        @($plan.Steps.Sql) | Should -Be @('ALTER TABLE "APP"."CLIENTE" DROP CONSTRAINT "CK_CLIENTE_ESTADO"', 'ALTER TABLE "APP"."CLIENTE" DROP COLUMN "ESTADO"')
        @($plan.Steps.Action | Select-Object -Unique) | Should -Be 'borrar'
        $plan.Steps[1].Data.Table | Should -Be 'CLIENTE'
        $plan.Steps[1].Data.Column | Should -Be 'ESTADO'
        $plan.Steps[1].Risk | Should -Match 'borra una columna'
        $plan.Extra.Count | Should -Be 0
    }

    It 'con -KeepExtra lo que sobra se informa y no genera ningún paso' {
        $sql = ($script:clienteSql -replace '(?m)^\s*"ESTADO"[^\n]*\n', '') -replace '(?s),\s*CONSTRAINT "CK_CLIENTE_ESTADO".*?ENABLE', ''
        $rows = $script:clienteRows.Clone()
        $rows.Tables = @(@('CLIENTE'), @('OTRA')); $rows.Columns = @($script:clienteRows.Columns) + @(, (Col OTRA ID NUMBER 22))
        $rows.Sequences = @(, @('SEQ_SUELTA', '1', '999', '1', 'N', 'N', '20'))
        $rows.Views = @(, @('V_SUELTA', 'select 1 x from dual'))
        $rows.Synonyms = @(, @('S_SUELTO', 'OTRO', 'T', $null))
        $rows.Source = @{ 'FUNCTION|F_SUELTA' = 'function f_suelta return number is begin return 1; end;' }
        $rows.Comments = @($script:clienteRows.Comments) + @(, @('CLIENTE', 'NOMBRE', 'el nombre'))
        $plan = Get-Plan (New-Desired @{ 'cliente.sql' = $sql }) (New-Actual $rows) -KeepExtra
        $plan.Steps.Count | Should -Be 0
        foreach ($label in 'columna CLIENTE.ESTADO', 'constraint CLIENTE.CK_CLIENTE_ESTADO', 'tabla OTRA', 'secuencia SEQ_SUELTA', 'vista V_SUELTA', 'sinónimo S_SUELTO', 'function F_SUELTA', 'comentario CLIENTE.NOMBRE') {
            $plan.Extra | Should -Contain $label
        }
    }

    It 'un índice con otras columnas se borra y se crea de nuevo' {
        $sql = $script:clienteSql.Replace('("NOMBRE")', '("NOMBRE", "ESTADO")')
        $plan = Get-Plan (New-Desired @{ 'cliente.sql' = $sql }) (New-Actual $script:clienteRows)
        @($plan.Steps.Action) | Should -Be @('borrar', 'crear')
        $plan.Steps[0].Sql | Should -Be 'DROP INDEX "APP"."IX_CLIENTE_NOMBRE"'
        $plan.Steps[1].Sql | Should -Match '\("NOMBRE", "ESTADO"\)'
        $plan.Manual.Count | Should -Be 0
    }

    It 'una tabla que sobra se borra sola: sus índices y sus llaves foráneas se van con ella' {
        $rows = $script:clienteRows.Clone()
        $rows.Tables = @(@('CLIENTE'), @('OTRA'))
        $rows.Columns = @($script:clienteRows.Columns) + @((Col OTRA ID NUMBER 22), (Col OTRA IDCLIENTE NUMBER 22))
        $rows.Constraints = @($script:clienteRows.Constraints) + @(, @('FK_OTRA', 'R', 'OTRA', $null, 'ENABLED', 'USER NAME', $null, 'NO ACTION'))
        $rows.ConsColumns = @($script:clienteRows.ConsColumns) + @(, @('FK_OTRA', 'IDCLIENTE'))
        $rows.References = @(, @('FK_OTRA', 'APP', 'CLIENTE', 'ID'))
        $rows.Indexes = @($script:clienteRows.Indexes) + @(, @('IX_OTRA', 'OTRA', 'NONUNIQUE', 'NORMAL'))
        $rows.IndColumns = @($script:clienteRows.IndColumns) + @(, @('IX_OTRA', 1, 'IDCLIENTE', 'ASC'))
        $rows.Comments = @($script:clienteRows.Comments) + @(, @('OTRA', $null, 'tabla de paso'))
        $plan = Get-Plan (New-Desired @{ 'cliente.sql' = $script:clienteSql }) (New-Actual $rows)
        @($plan.Steps.Sql) | Should -Be 'DROP TABLE "APP"."OTRA"'
        $plan.Steps[0].Data.Table | Should -Be 'OTRA'
        $plan.Steps[0].Data.Column | Should -BeNullOrEmpty
    }

    It 'si sobran una tabla y la que ella referencia, la llave foránea se borra antes que las dos' {
        $rows = $script:clienteRows.Clone()
        $rows.Tables = @(@('CLIENTE'), @('A_PADRE'), @('HIJA'))
        $rows.Columns = @($script:clienteRows.Columns) + @((Col A_PADRE ID NUMBER 22), (Col HIJA ID NUMBER 22), (Col HIJA IDPADRE NUMBER 22))
        $rows.Constraints = @($script:clienteRows.Constraints) + @(
            , @('PK_PADRE', 'P', 'A_PADRE', $null, 'ENABLED', 'USER NAME', 'PK_PADRE', $null)
            , @('FK_HIJA', 'R', 'HIJA', $null, 'ENABLED', 'USER NAME', $null, 'NO ACTION')
            , @('FK_HIJA_SI', 'R', 'HIJA', $null, 'ENABLED', 'USER NAME', $null, 'NO ACTION')
        )
        $rows.ConsColumns = @($script:clienteRows.ConsColumns) + @(@('PK_PADRE', 'ID'), @('FK_HIJA', 'IDPADRE'), @('FK_HIJA_SI', 'ID'))
        $rows.References = @(@('FK_HIJA', 'APP', 'A_PADRE', 'ID'), @('FK_HIJA_SI', 'APP', 'HIJA', 'ID'))
        $plan = Get-Plan (New-Desired @{ 'cliente.sql' = $script:clienteSql }) (New-Actual $rows)
        # La que se referencia a sí misma se va con su tabla; la que apunta a A_PADRE, antes.
        @($plan.Steps.Sql) | Should -Be @('ALTER TABLE "APP"."HIJA" DROP CONSTRAINT "FK_HIJA"', 'DROP TABLE "APP"."A_PADRE"', 'DROP TABLE "APP"."HIJA"')
    }

    It 'la llave primaria que sobra se borra con su índice, salvo que el repositorio declare ese índice' {
        $sinPk = $script:clienteSql -replace '(?s)\s*CONSTRAINT "PK_CLIENTE" PRIMARY KEY \("ID"\)\s*USING INDEX\s+ENABLE,', ''
        $sinPk | Should -Not -Match 'PK_CLIENTE'
        (Get-Plan (New-Desired @{ 'cliente.sql' = $sinPk }) (New-Actual $script:clienteRows)).Steps.Sql | Should -Be 'ALTER TABLE "APP"."CLIENTE" DROP CONSTRAINT "PK_CLIENTE" DROP INDEX'
        $files = @{ 'cliente.sql' = $sinPk; 'pk.sql' = 'CREATE UNIQUE INDEX "APP"."PK_CLIENTE" ON "APP"."CLIENTE" ("ID");' }
        (Get-Plan (New-Desired $files) (New-Actual $script:clienteRows)).Steps.Sql | Should -Be 'ALTER TABLE "APP"."CLIENTE" DROP CONSTRAINT "PK_CLIENTE" KEEP INDEX'
    }

    It 'una llave primaria que cambia se recrea; si la referencian llaves foráneas es manual' {
        $sql = $script:clienteSql.Replace('PRIMARY KEY ("ID")', 'PRIMARY KEY ("ID", "NOMBRE")')
        $plan = Get-Plan (New-Desired @{ 'cliente.sql' = $sql }) (New-Actual $script:clienteRows)
        @($plan.Steps.Action) | Should -Be @('borrar', 'agregar')
        $plan.Steps[0].Sql | Should -Be 'ALTER TABLE "APP"."CLIENTE" DROP CONSTRAINT "PK_CLIENTE" DROP INDEX'

        $rows = $script:clienteRows.Clone()
        $rows.Constraints = @($script:clienteRows.Constraints) + @(, @('FK_P', 'R', 'PEDIDO', $null, 'ENABLED', 'USER NAME', $null, 'NO ACTION'))
        $rows.ConsColumns = @($script:clienteRows.ConsColumns) + @(, @('FK_P', 'IDCLIENTE'))
        $rows.References = @(, @('FK_P', 'APP', 'CLIENTE', 'ID'))
        $fk = 'ALTER TABLE "APP"."PEDIDO" ADD CONSTRAINT "FK_P" FOREIGN KEY ("IDCLIENTE") REFERENCES "APP"."CLIENTE" ("ID") ENABLE;'
        $plan = Get-Plan (New-Desired @{ 'cliente.sql' = $sql; 'fk.sql' = $fk }) (New-Actual $rows)
        $plan.Steps.Count | Should -Be 0
        $plan.Manual | Should -Match 'constraint CLIENTE.PK_CLIENTE.*llaves foráneas'
    }

    It 'un constraint deshabilitado en un lado y habilitado en el otro se corrige con MODIFY CONSTRAINT' {
        $rows = $script:clienteRows.Clone()
        $rows.Constraints = @(
            , @('PK_CLIENTE', 'P', 'CLIENTE', $null, 'ENABLED', 'USER NAME', 'PK_CLIENTE', $null)
            , @('CK_CLIENTE_ESTADO', 'C', 'CLIENTE', "ESTADO IN ('A', 'I')", 'DISABLED', 'USER NAME', $null, $null)
            , @('SYS_C001', 'C', 'CLIENTE', '"ID" IS NOT NULL', 'ENABLED', 'GENERATED NAME', $null, $null)
        )
        $step = (Get-Plan (New-Desired @{ 'cliente.sql' = $script:clienteSql }) (New-Actual $rows)).Steps
        $step.Action | Should -Be 'habilitar'
        $step.Sql | Should -Be 'ALTER TABLE "APP"."CLIENTE" MODIFY CONSTRAINT "CK_CLIENTE_ESTADO" ENABLE'
        $step.Risk | Should -Match 'valida las filas'
    }

    It 'código, vista y sinónimo que sobran se borran; el cuerpo se va con su paquete' {
        $rows = $script:clienteRows.Clone()
        $rows.Views = @(, @('V_SUELTA', 'select 1 x from dual'))
        $rows.Synonyms = @(, @('S_SUELTO', 'OTRO', 'T', $null))
        $rows.Triggers = @(, @('TR_SUELTO', 'ENABLED'))
        $rows.Source = @{
            'FUNCTION|F_SUELTA'      = 'function f_suelta return number is begin return 1; end;'
            'PACKAGE|PKG_SUELTO'     = 'package pkg_suelto is end;'
            'PACKAGE BODY|PKG_SUELTO' = 'package body pkg_suelto is end;'
            'PACKAGE|PKG_QUEDA'      = 'package pkg_queda is end;'
            'PACKAGE BODY|PKG_QUEDA' = 'package body pkg_queda is end;'
            'TRIGGER|TR_SUELTO'      = 'trigger tr_suelto before insert on cliente begin null; end;'
        }
        $files = @{ 'cliente.sql' = $script:clienteSql; 'pkg_queda.pks' = "create or replace package pkg_queda is end;`n/`n" }
        $plan = Get-Plan (New-Desired $files) (New-Actual $rows)
        @($plan.Steps.Sql) | Should -Be @(
            'DROP TRIGGER "APP"."TR_SUELTO"'
            'DROP SYNONYM "APP"."S_SUELTO"'
            'DROP VIEW "APP"."V_SUELTA"'
            'DROP PACKAGE BODY "APP"."PKG_QUEDA"'
            'DROP FUNCTION "APP"."F_SUELTA"'
            'DROP PACKAGE "APP"."PKG_SUELTO"'
        )
        @($plan.Steps.Risk) | Should -Not -Contain ''
    }

    It 'un comentario que el repositorio ya no declara se vacía; el de una tabla que se borra, no' {
        $rows = $script:clienteRows.Clone()
        $rows.Tables = @(@('CLIENTE'), @('OTRA')); $rows.Columns = @($script:clienteRows.Columns) + @(, (Col OTRA ID NUMBER 22))
        $rows.Comments = @($script:clienteRows.Comments) + @(@('CLIENTE', 'NOMBRE', 'el nombre'), @('OTRA', 'ID', 'x'))
        $plan = Get-Plan (New-Desired @{ 'cliente.sql' = $script:clienteSql }) (New-Actual $rows)
        @($plan.Steps.Sql) | Should -Be @('DROP TABLE "APP"."OTRA"', "COMMENT ON COLUMN `"APP`".`"CLIENTE`".`"NOMBRE`" IS ''")
    }

    It 'los borrados van antes que las creaciones, de lo dependiente a lo básico' {
        $rows = $script:clienteRows.Clone()
        $rows.Tables = @(@('CLIENTE'), @('OTRA')); $rows.Columns = @($script:clienteRows.Columns) + @((Col OTRA ID NUMBER 22), (Col CLIENTE VIEJA NUMBER 22))
        $rows.Constraints = @($script:clienteRows.Constraints) + @(, @('FK_C', 'R', 'CLIENTE', $null, 'ENABLED', 'USER NAME', $null, 'NO ACTION'))
        $rows.ConsColumns = @($script:clienteRows.ConsColumns) + @(, @('FK_C', 'VIEJA'))
        $rows.References = @(, @('FK_C', 'APP', 'OTRA', 'ID'))
        $rows.Indexes = @($script:clienteRows.Indexes) + @(, @('IX_VIEJA', 'CLIENTE', 'NONUNIQUE', 'NORMAL'))
        $rows.IndColumns = @($script:clienteRows.IndColumns) + @(, @('IX_VIEJA', 1, 'VIEJA', 'ASC'))
        $rows.Views = @(, @('V_SUELTA', 'select 1 x from dual'))
        $rows.Triggers = @(, @('TR_SUELTO', 'ENABLED'))
        $rows.Source = @{ 'TRIGGER|TR_SUELTO' = 'trigger tr_suelto before insert on cliente begin null; end;'; 'FUNCTION|F_SUELTA' = 'function f_suelta return number is begin return 1; end;'; 'TYPE|T_SUELTO' = 'type t_suelto as object (a number);' }
        $files = @{ 'cliente.sql' = $script:clienteSql; 's.sql' = 'CREATE SEQUENCE "APP"."S_NUEVA";' }
        $steps = (Get-Plan (New-Desired $files) (New-Actual $rows)).Steps
        @($steps | ForEach-Object { "$($_.Action) $($_.Kind)" }) | Should -Be @('borrar TRIGGER', 'borrar FOREIGN KEY', 'borrar VIEW', 'borrar INDEX', 'borrar FUNCTION', 'borrar COLUMN', 'borrar TABLE', 'borrar TYPE', 'crear SEQUENCE')
    }

    It 'el índice que respalda la llave primaria no se informa como sobrante' {
        (Get-Plan (New-Desired @{ 'cliente.sql' = $script:clienteSql }) (New-Actual $script:clienteRows)).Extra | Should -Not -Contain 'índice PK_CLIENTE'
    }

    It 'un objeto del servidor que no está en el repositorio se borra' {
        $rows = $script:clienteRows.Clone()
        $rows.Sequences = @(, @('SEQ_SUELTA', '1', '999', '1', 'N', 'N', '20'))
        $plan = Get-Plan (New-Desired @{ 'cliente.sql' = $script:clienteSql }) (New-Actual $rows)
        $plan.Steps.Sql | Should -Be 'DROP SEQUENCE "APP"."SEQ_SUELTA"'
        $plan.Steps.Risk | Should -Be 'borra una secuencia'
        $plan.Extra.Count | Should -Be 0
    }

    It 'una secuencia cambia solo en los atributos que difieren' {
        $d = New-Desired @{ 's.sql' = 'CREATE SEQUENCE "APP"."S" MINVALUE 1 MAXVALUE 999 INCREMENT BY 5 CACHE 20 NOORDER NOCYCLE ;' }
        $a = New-Actual @{ Sequences = @(, @('S', '1', '999', '1', 'N', 'N', '20')) }
        (Get-Plan $d $a).Steps.Sql | Should -Be 'ALTER SEQUENCE "APP"."S" INCREMENT BY 5'
    }

    It 'una llave foránea nueva se agrega; con otra regla de borrado se borra y se agrega' {
        $fk = 'ALTER TABLE "APP"."PEDIDO" ADD CONSTRAINT "FK_P" FOREIGN KEY ("IDCLIENTE") REFERENCES "APP"."CLIENTE" ("ID") ON DELETE CASCADE ENABLE;'
        (Get-Plan (New-Desired @{ 'fk.sql' = $fk }) (New-Actual @{})).Steps.Action | Should -Be 'agregar'
        $rows = @{
            Constraints = @(, @('FK_P', 'R', 'PEDIDO', $null, 'ENABLED', 'USER NAME', $null, 'NO ACTION'))
            ConsColumns = @(@('FK_P', 'IDCLIENTE'))
            References  = @(, @('FK_P', 'APP', 'CLIENTE', 'ID'))
        }
        $plan = Get-Plan (New-Desired @{ 'fk.sql' = $fk }) (New-Actual $rows)
        @($plan.Steps.Action) | Should -Be @('borrar', 'agregar')
        $plan.Steps[0].Sql | Should -Be 'ALTER TABLE "APP"."PEDIDO" DROP CONSTRAINT "FK_P"'
        $plan.Steps[1].Sql | Should -Match 'ON DELETE CASCADE'
        $plan.Manual.Count | Should -Be 0
    }

    It 'los pasos salen en orden de dependencia' {
        $files = @{
            'a.sql' = "create or replace package body p is end;`n/`n"
            'b.sql' = "create or replace package p is end;`n/`n"
            'c.sql' = 'ALTER TABLE "APP"."T" ADD CONSTRAINT "FK" FOREIGN KEY ("A") REFERENCES "APP"."T" ("A");'
            'd.sql' = 'CREATE TABLE "APP"."T" ("A" NUMBER);'
            'e.sql' = 'CREATE SEQUENCE "APP"."S";'
        }
        @((Get-Plan (New-Desired $files) (New-Actual @{})).Steps.Kind) | Should -Be @('SEQUENCE', 'TABLE', 'FOREIGN KEY', 'PACKAGE', 'PACKAGE BODY')
    }
}

Describe 'Invoke-OraSchema: lo que la lectura rechaza antes de conectarse' {

    It 'un objeto PL/SQL sin la línea "/" final' {
        $d = New-Desired @{ 't.sql' = "CREATE OR REPLACE TRIGGER `"APP`".`"TR`" BEFORE INSERT ON c BEGIN NULL; END;`n`nALTER TRIGGER `"APP`".`"TR`" ENABLE" }
        $d.Problems | Should -Match "no termina en una línea con solo '/'"
        $d.Code.Count | Should -Be 0
    }

    It 'dos objetos PL/SQL con <Case> entre ellos' -ForEach @(
        @{ Case = 'un comentario'; Between = "-- cuerpo`n" }
        @{ Case = 'una orden de SQL*Plus'; Between = "show errors`n" }
        @{ Case = 'nada'; Between = '' }
    ) {
        $d = New-Desired @{ 'p.sql' = "CREATE OR REPLACE PACKAGE p IS END;`n/`n${Between}CREATE OR REPLACE PACKAGE BODY p IS END;`n/`n" }
        $d.Problems.Count | Should -BeGreaterThan 0
        $d.Code.Count | Should -Be 0
    }

    It 'un segundo objeto PL/SQL sin terminador' {
        $d = New-Desired @{ 'p.sql' = "CREATE OR REPLACE PACKAGE p IS END;`n/`nCREATE OR REPLACE PACKAGE BODY p IS END;`n" }
        $d.Problems.Count | Should -BeGreaterThan 0
        $d.Code.Count | Should -Be 0
    }

    It 'código envuelto cuya última línea es parte del texto y no el terminador' {
        $head = "CREATE OR REPLACE FUNCTION `"APP`".`"F`" wrapped`na000000`nb2`nabcd`n8`n20 7`n"
        (New-Desired @{ 'ok.sql' = $head + "ABCDE`n/`n/`n" }).Problems.Count | Should -Be 0
        (New-Desired @{ 'mal.sql' = $head + "ABCDE`n/`n" }).Problems | Should -Match 'código envuelto no termina'
    }

    It 'sentencias SQL separadas por "/" en vez de ";"' {
        $d = New-Desired @{ 't.sql' = "CREATE TABLE `"APP`".`"T`" (`"A`" NUMBER)`n/`nCREATE TABLE `"APP`".`"T2`" (`"A`" NUMBER)`n/`n" }
        $d.Problems | Should -Match "separa sentencias con una línea '/'"
        $d.Tables.Count | Should -Be 0
    }

    It 'una sola sentencia SQL terminada en "/" se acepta sin la "/"' {
        $d = New-Desired @{ 't.sql' = "CREATE TABLE `"APP`".`"T`" (`"A`" NUMBER)`n/`n" }
        $d.Problems.Count | Should -Be 0
        $d.Tables['T'].Sql | Should -Not -Match '/'
    }

    It 'una vista con una división sola en una línea se acepta' {
        $d = New-Desired @{ 'v.sql' = "CREATE OR REPLACE VIEW v AS select a`n/`n2 mitad from t;" }
        $d.Problems.Count | Should -Be 0
        $d.Views['V'].Text | Should -Match "a\n/\n2 mitad"
    }

    It 'una comilla sin cerrar' {
        (New-Desired @{ 'c.sql' = "COMMENT ON TABLE t IS 'sin cerrar;" }).Problems | Should -Match 'comilla sin cerrar'
    }

    It 'un literal q se lee entero, con sus comillas y su punto y coma' {
        InModuleScope macss-devops {
            $r = Split-OraSchemaStatement -Text "CREATE TABLE t (c VARCHAR2(30) DEFAULT q'[it's; ok)]');`nCREATE SEQUENCE s;"
            $r.Count | Should -Be 2
            $r[0] | Should -Match "q'\[it's; ok\)\]'\)$"
        }
    }

    It 'un comentario sobre un objeto de otro esquema' {
        (New-Desired @{ 'c.sql' = "COMMENT ON TABLE `"OTRO`".`"CLIENTE`" IS 'x';" }).Problems | Should -Match "esquema 'OTRO'"
        (New-Desired @{ 'c.sql' = "COMMENT ON COLUMN otro.cliente.id IS 'x';" }).Problems | Should -Match "esquema 'OTRO'"
        (New-Desired @{ 'c.sql' = "COMMENT ON COLUMN app.cliente.id IS 'x';" }).Comments.Keys | Should -Be 'CLIENTE.ID'
    }

    It 'un índice sobre una tabla de otro esquema' {
        (New-Desired @{ 'i.sql' = 'CREATE INDEX "APP"."IX" ON "OTRO"."T" ("A");' }).Problems | Should -Match "esquema 'OTRO'"
    }

    It 'una columna con <Case>' -ForEach @(
        @{ Case = 'NOT NULL sin validar'; Def = '"C" NUMBER NOT NULL ENABLE NOVALIDATE' }
        @{ Case = 'NOT NULL deshabilitado'; Def = '"C" NUMBER NOT NULL DISABLE' }
        @{ Case = 'llave primaria en línea tras un DEFAULT'; Def = '"C" NUMBER DEFAULT 1 PRIMARY KEY' }
        @{ Case = 'check en línea tras un DEFAULT'; Def = '"C" NUMBER DEFAULT 0 CONSTRAINT ck CHECK (c > 0)' }
        @{ Case = 'referencia en línea'; Def = '"C" NUMBER REFERENCES otra (id)' }
        @{ Case = 'expresión virtual'; Def = '"C" NUMBER GENERATED ALWAYS AS ("A" * 2) VIRTUAL' }
    ) {
        (New-Desired @{ 't.sql' = "CREATE TABLE t (`"A`" NUMBER, $Def);" }).Problems.Count | Should -BeGreaterThan 0
    }

    It 'una palabra reservada dentro del texto de un DEFAULT no es una cláusula' {
        $d = New-Desired @{ 't.sql' = "CREATE TABLE t (`"A`" VARCHAR2(40) DEFAULT 'CHECK NOT NULL' NOT NULL ENABLE);" }
        $d.Problems.Count | Should -Be 0
        $d.Tables['T'].ColumnMap['A'].Default | Should -Be "'CHECK NOT NULL'"
        $d.Tables['T'].ColumnMap['A'].NotNull | Should -BeTrue
    }

    It 'una tabla particionada' {
        (New-Desired @{ 't.sql' = 'CREATE TABLE t ("A" NUMBER) PARTITION BY RANGE ("A") (PARTITION p1 VALUES LESS THAN (10));' }).Problems | Should -Match 'particionada'
    }

    It 'un archivo que no es UTF-8' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("ora-enc-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            [IO.File]::WriteAllBytes((Join-Path $dir 'f.sql'), [Text.Encoding]::GetEncoding(28591).GetBytes("create or replace function f return varchar2 is begin return 'A" + [char]0xD1 + "O'; end;`n/`n"))
            $m = InModuleScope macss-devops -Parameters @{ Dir = $dir } { Read-OraSchemaRepo -Path $Dir -Schema 'APP' }
            $m.Problems | Should -Match 'no es UTF-8 válido'
            $m.Code.Count | Should -Be 0
        }
        finally { Remove-Item -LiteralPath $dir -Recurse -Force }
    }
}

Describe 'Invoke-OraSchema: diferencias que no deben pasar por "sin cambios"' {

    It 'los espacios dentro de una cadena se conservan en el SQL y en la comparación' {
        $sql = $script:clienteSql.Replace("DEFAULT 'A',", "DEFAULT 'A',`n`t`"FASE`" VARCHAR2(20) DEFAULT 'EN  PROCESO',")
        (Get-Plan (New-Desired @{ 'cliente.sql' = $sql }) (New-Actual $script:clienteRows)).Steps.Sql | Should -Be 'ALTER TABLE "APP"."CLIENTE" ADD ("FASE" VARCHAR2(20) DEFAULT ''EN  PROCESO'')'
        InModuleScope macss-devops {
            (ConvertTo-OraSchemaCompact -Text "B <> ' '") | Should -Not -Be (ConvertTo-OraSchemaCompact -Text "B <> ''")
            (ConvertTo-OraSchemaDefaultKey -Default "'EN  PROCESO'") | Should -Not -Be (ConvertTo-OraSchemaDefaultKey -Default "'EN PROCESO'")
        }
    }

    It 'un trigger deshabilitado en el servidor que el repositorio no declara deshabilitado' {
        $file = "CREATE OR REPLACE TRIGGER `"APP`".`"TR`" BEFORE INSERT ON c BEGIN NULL; END;`n/`n"
        $same = New-Actual @{ Source = @{ 'TRIGGER|TR' = "TRIGGER `"APP`".`"TR`" BEFORE INSERT ON c BEGIN NULL; END;" }; Triggers = @(, @('TR', 'DISABLED')) }
        $step = (Get-Plan (New-Desired @{ 't.sql' = $file }) $same).Steps
        $step.Action | Should -Be 'habilitar'
        $step.Sql | Should -Be 'ALTER TRIGGER "APP"."TR" ENABLE'

        $other = New-Actual @{ Source = @{ 'TRIGGER|TR' = "TRIGGER TR BEFORE UPDATE ON c BEGIN NULL; END;" }; Triggers = @(, @('TR', 'DISABLED')) }
        $step = (Get-Plan (New-Desired @{ 't.sql' = $file }) $other).Steps
        $step.Action | Should -Be 'reemplazar'
        $step.Risk | Should -Match 'queda habilitado'
    }

    It 'una llave foránea deshabilitada en el servidor y habilitada en el repositorio se habilita' {
        $fk = 'ALTER TABLE "APP"."PEDIDO" ADD CONSTRAINT "FK_P" FOREIGN KEY ("IDCLIENTE") REFERENCES "APP"."CLIENTE" ("ID") ENABLE;'
        $rows = @{
            Constraints = @(, @('FK_P', 'R', 'PEDIDO', $null, 'DISABLED', 'USER NAME', $null, 'NO ACTION'))
            ConsColumns = @(, @('FK_P', 'IDCLIENTE'))
            References  = @(, @('FK_P', 'APP', 'CLIENTE', 'ID'))
        }
        $plan = Get-Plan (New-Desired @{ 'fk.sql' = $fk }) (New-Actual $rows)
        $plan.Steps.Action | Should -Be 'habilitar'
        $plan.Steps.Sql | Should -Be 'ALTER TABLE "APP"."PEDIDO" MODIFY CONSTRAINT "FK_P" ENABLE'
        $plan.Manual.Count | Should -Be 0
    }

    It 'un CHECK con nombre que dice IS NOT NULL no se agrega en cada plan' {
        $sql = $script:clienteSql.Replace('CONSTRAINT "CK_CLIENTE_ESTADO" CHECK (ESTADO IN (''A'', ''I'')) ENABLE', 'CONSTRAINT "CK_CLIENTE_ESTADO" CHECK ("ESTADO" IS NOT NULL) ENABLE')
        $rows = $script:clienteRows.Clone()
        $rows.Constraints = @(
            , @('PK_CLIENTE', 'P', 'CLIENTE', $null, 'ENABLED', 'USER NAME', 'PK_CLIENTE', $null)
            , @('CK_CLIENTE_ESTADO', 'C', 'CLIENTE', '"ESTADO" IS NOT NULL', 'ENABLED', 'USER NAME', $null, $null)
            , @('SYS_C001', 'C', 'CLIENTE', '"ID" IS NOT NULL', 'ENABLED', 'GENERATED NAME', $null, $null)
        )
        $plan = Get-Plan (New-Desired @{ 'cliente.sql' = $sql }) (New-Actual $rows)
        $plan.Steps.Count | Should -Be 0
        $plan.Extra.Count | Should -Be 0
    }

    It 'un índice y un sinónimo escritos a mano, sin comillas, coinciden con el diccionario' {
        $files = @{
            'cliente.sql' = $script:clienteSql.Replace('CREATE INDEX "APP"."IX_CLIENTE_NOMBRE" ON "APP"."CLIENTE" ("NOMBRE")', 'create index ix_cliente_nombre on cliente (nombre asc)')
            'ux.sql'      = 'create unique index ux_cliente on cliente (upper(nombre), estado desc);'
            's.sql'       = 'create or replace synonym s_t for otro.tabla;'
        }
        $rows = $script:clienteRows.Clone()
        $rows.Indexes = @($script:clienteRows.Indexes) + @(, @('UX_CLIENTE', 'CLIENTE', 'UNIQUE', 'FUNCTION-BASED NORMAL'))
        $rows.IndColumns = @($script:clienteRows.IndColumns) + @(@('UX_CLIENTE', 1, 'SYS_NC00004$', 'ASC'), @('UX_CLIENTE', 2, 'SYS_NC00005$', 'DESC'))
        $rows.IndExprs = @(@('UX_CLIENTE', 1, 'UPPER("NOMBRE")'), @('UX_CLIENTE', 2, '"ESTADO"'))
        $rows.Synonyms = @(, @('S_T', 'OTRO', 'TABLA', $null))
        $d = New-Desired $files
        $d.Problems.Count | Should -Be 0
        $plan = Get-Plan $d (New-Actual $rows)
        $plan.Steps.Count | Should -Be 0
        $plan.Manual.Count | Should -Be 0
    }

    It 'un índice sobre una función propia coincide aunque Oracle le anteponga el esquema' {
        $files = @{ 'cliente.sql' = $script:clienteSql; 'ixf.sql' = "create index ixf on cliente (f_nueva(nombre), nvl(estado, 'APP.X'));" }
        $rows = $script:clienteRows.Clone()
        $rows.Indexes = @($script:clienteRows.Indexes) + @(, @('IXF', 'CLIENTE', 'NONUNIQUE', 'FUNCTION-BASED NORMAL'))
        $rows.IndColumns = @($script:clienteRows.IndColumns) + @(@('IXF', 1, 'SYS_NC00004$', 'ASC'), @('IXF', 2, 'SYS_NC00005$', 'ASC'))
        $rows.IndExprs = @(@('IXF', 1, '"APP"."F_NUEVA"("NOMBRE")'), @('IXF', 2, 'NVL("ESTADO",''APP.X'')'))
        $plan = Get-Plan (New-Desired $files) (New-Actual $rows)
        $plan.Steps.Count | Should -Be 0
        $plan.Manual.Count | Should -Be 0
        InModuleScope macss-devops { Remove-OraSchemaOwner -Schema 'app' -Text "APP.F(A,'APP.X',OTRO.APP.G(B),XAPP.H(C))" | Should -Be "F(A,'APP.X',OTRO.APP.G(B),XAPP.H(C))" }
    }

    It 'un índice sobre una función y una vista van después de la función que usan' {
        $files = @{
            'cliente.sql' = $script:clienteSql
            'a.sql' = 'CREATE INDEX "APP"."IXF" ON "APP"."CLIENTE" ("APP"."F_NUEVA"("NOMBRE"));'
            'b.sql' = 'CREATE OR REPLACE VIEW "APP"."A_VISTA" AS select f_nueva(nombre) x from cliente;'
            'c.sql' = "create or replace function f_nueva(p varchar2) return varchar2 deterministic is begin return p; end;`n/`n"
        }
        $steps = (Get-Plan (New-Desired $files) (New-Actual $script:clienteRows)).Steps
        @($steps.Kind) | Should -Be @('FUNCTION', 'VIEW', 'INDEX')
    }
}

Describe 'Invoke-OraSchema: ejecución y verificación del plan' {

    BeforeAll {
        $script:newStep = { param($Kind, $Name) [pscustomobject]@{ Phase = 0; Kind = $Kind; Name = $Name; Action = 'crear'; Sql = "create $Kind $Name"; Risk = ''; Detail = '' } }
    }

    It 'una vista que depende de otra del mismo plan se reintenta y el orden final es válido' {
        $steps = @((& $script:newStep 'FUNCTION' 'F'), (& $script:newStep 'VIEW' 'A_SOBRE_Z'), (& $script:newStep 'VIEW' 'Z_BASE'), (& $script:newStep 'INDEX' 'IXF'))
        $sent = InModuleScope macss-devops -Parameters @{ Steps = $steps } {
            $script:sent = New-Object System.Collections.Generic.List[string]
            Mock Invoke-OraSchemaNonQuery {
                if ($Sql -eq 'create VIEW A_SOBRE_Z' -and $script:sent -notcontains 'create VIEW Z_BASE') { throw 'ORA-00942: table or view does not exist' }
                $script:sent.Add($Sql)
            }
            Invoke-OraSchemaPlan -Connection 'x' -Schema 'APP' -Steps $Steps 6>$null
            , $script:sent.ToArray()
        }
        $sent | Should -Be @('ALTER SESSION SET CURRENT_SCHEMA = "APP"', 'create FUNCTION F', 'create VIEW Z_BASE', 'create VIEW A_SOBRE_Z', 'create INDEX IXF')
    }

    It 'una vista que no se puede crear detiene el plan antes del paso siguiente, con el error de Oracle' {
        $steps = @((& $script:newStep 'VIEW' 'ROTA'), (& $script:newStep 'VIEW' 'BUENA'), (& $script:newStep 'INDEX' 'IXF'))
        InModuleScope macss-devops -Parameters @{ Steps = $steps } {
            $script:sent = New-Object System.Collections.Generic.List[string]
            Mock Invoke-OraSchemaNonQuery { if ($Sql -eq 'create VIEW ROTA') { throw 'ORA-00942: table or view does not exist' }; $script:sent.Add($Sql) }
            { Invoke-OraSchemaPlan -Connection 'x' -Schema 'APP' -Steps $Steps 6>$null } | Should -Throw '*crear view ROTA*ORA-00942*Pasos ya aplicados: 1 de 3*'
            $script:sent | Should -Not -Contain 'create INDEX IXF'
        }
    }

    It 'un paso que no es una vista falla de inmediato' {
        $steps = @((& $script:newStep 'TABLE' 'T'), (& $script:newStep 'INDEX' 'IX'))
        InModuleScope macss-devops -Parameters @{ Steps = $steps } {
            Mock Invoke-OraSchemaNonQuery { if ($Sql -eq 'create TABLE T') { throw 'ORA-00955: name is already used' } }
            { Invoke-OraSchemaPlan -Connection 'x' -Schema 'APP' -Steps $Steps 6>$null } | Should -Throw '*crear table T*ORA-00955*Pasos ya aplicados: 0 de 2*'
            Should -Invoke Invoke-OraSchemaNonQuery -Times 0 -Exactly -ParameterFilter { $Sql -eq 'create INDEX IX' }
        }
    }

    It 'una vista con "*" en su lista de columnas se rechaza; dentro de una subconsulta o de count(*) no' {
        (New-Desired @{ 'v.sql' = 'CREATE OR REPLACE VIEW v AS select * from t;' }).Problems | Should -Match "usa '\*'"
        (New-Desired @{ 'v.sql' = 'CREATE OR REPLACE VIEW v AS select x.*, 1 uno from t x;' }).Problems | Should -Match "usa '\*'"
        (New-Desired @{ 'v.sql' = 'CREATE OR REPLACE VIEW v AS select a, t.* from t;' }).Problems | Should -Match "usa '\*'"
        (New-Desired @{ 'v.sql' = "CREATE OR REPLACE VIEW v AS select q.a, count(*) n, a * 2 doble, '* from' txt from (select * from t) q group by q.a;" }).Problems.Count | Should -Be 0
    }
}

Describe 'Invoke-OraSchema: el plan que se aplica es el que se mostró' {

    BeforeAll {
        # Repositorio real en disco y servidor simulado: se cambian solo la huella y el catálogo.
        $script:repo = Join-Path ([IO.Path]::GetTempPath()) ("ora-fp-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $script:repo 'app') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $script:repo 'oraschema.yaml'), "schemas:`n  - name: APP`n    path: app`n")
        [IO.File]::WriteAllText((Join-Path $script:repo '.env'), "ORAHOST=h`nORASERVICE=s`nORAUSER=u`nORAPASSWORD=p`n")
        [IO.File]::WriteAllText((Join-Path $script:repo 'app/cliente.sql'), $script:clienteSql)
        [IO.File]::WriteAllText((Join-Path $script:repo 'app/s.sql'), 'CREATE SEQUENCE "APP"."S" MINVALUE 1 MAXVALUE 999 INCREMENT BY 1 CACHE 20 NOORDER NOCYCLE ;')

        $script:before = New-Actual $script:clienteRows
        $rows = $script:clienteRows.Clone(); $rows.Sequences = @(, @('S', '1', '999', '1', 'N', 'N', '20'))
        $script:after = New-Actual $rows
        $rows = $script:clienteRows.Clone(); $rows.Sequences = @(, @('OTRA', '1', '999', '1', 'N', 'N', '20')); $rows.Tables = @(); $rows.Columns = @(); $rows.Constraints = @(); $rows.ConsColumns = @(); $rows.Indexes = @(); $rows.IndColumns = @()
        $script:distinto = New-Actual $rows

        # Ejecuta -Apply con las huellas y los catálogos que el "servidor" devuelve en cada lectura.
        function Invoke-Apply([string[]]$Prints, [object[]]$Catalogs) {
            InModuleScope macss-devops -Parameters @{ Repo = $script:repo; Prints = $Prints; Catalogs = $Catalogs } {
                $script:fpCalls = 0; $script:catCalls = 0; $script:fpPrints = $Prints; $script:fpCatalogs = $Catalogs
                Mock Initialize-OraSchemaDriver { }
                Mock Open-OraSchemaConnection { [pscustomobject]@{ ServerVersion = '11.2.0.4.0' } | Add-Member -MemberType ScriptMethod -Name Dispose -Value { } -PassThru }
                Mock Get-OraSchemaFingerprint { $script:fpPrints[$script:fpCalls++] }
                Mock Read-OraSchemaCatalog { $script:fpCatalogs[$script:catCalls++] }
                Mock Invoke-OraSchemaPlan { }
                Mock Test-OraSchemaPostApply { }
                Push-Location $Repo
                try { Invoke-OraSchema -Apply -AutoApprove 6>$null; 'APLICADO' } catch { "THROW: $($_.Exception.Message)" } finally { Pop-Location }
                Should -Invoke Invoke-OraSchemaPlan -Times $(if ($script:expectApplied) { 1 } else { 0 }) -Exactly
            }
        }
    }
    AfterAll { Remove-Item -LiteralPath $script:repo -Recurse -Force -ErrorAction SilentlyContinue }

    It 'si el esquema no cambió, aplica' {
        InModuleScope macss-devops { $script:expectApplied = $true }
        Invoke-Apply @('A', 'A') @($script:before, $script:after) | Should -Be 'APLICADO'
    }

    It 'si hubo actividad ajena y el plan recalculado es idéntico, aplica' {
        InModuleScope macss-devops { $script:expectApplied = $true }
        Invoke-Apply @('A', 'B') @($script:before, $script:before, $script:after) | Should -Be 'APLICADO'
    }

    It 'si el plan recalculado difiere del mostrado, no aplica nada' {
        InModuleScope macss-devops { $script:expectApplied = $false }
        Invoke-Apply @('A', 'B') @($script:before, $script:distinto) | Should -Match '^THROW: El esquema ''APP'' cambió .* no se le aplicó nada'
    }

    It 'si después de aplicar el plan no sale vacío, la orden falla' {
        InModuleScope macss-devops { $script:expectApplied = $true }
        Invoke-Apply @('A', 'A') @($script:before, $script:before) | Should -Match '^THROW: Se aplicó, pero la verificación encontró 1 problema'
    }

    It '-Apply:$false se comporta como -Plan: no aplica' {
        InModuleScope macss-devops -Parameters @{ Repo = $script:repo; Catalog = $script:before } {
            Mock Initialize-OraSchemaDriver { }
            Mock Open-OraSchemaConnection { [pscustomobject]@{ ServerVersion = '11.2.0.4.0' } | Add-Member -MemberType ScriptMethod -Name Dispose -Value { } -PassThru }
            Mock Get-OraSchemaFingerprint { 'A' }
            Mock Read-OraSchemaCatalog { $Catalog }
            Mock Invoke-OraSchemaPlan { }
            Push-Location $Repo
            try { $out = Invoke-OraSchema -Apply:$false 6>&1 | Out-String } finally { Pop-Location }
            $out | Should -Match 'Modo:\s+PLAN'
            Should -Invoke Invoke-OraSchemaPlan -Times 0 -Exactly
        }
    }
}

Describe 'Invoke-OraSchema: configuración y destino' {

    It 'el esquema no puede venir del env file' {
        InModuleScope macss-devops {
            { Resolve-OraSchemaTarget -EnvVars @{ ORAHOST = 'h'; ORASERVICE = 's'; ORAUSER = 'u'; ORAPASSWORD = 'p'; ORASCHEMA = 'X' } -EnvFile '.env' } | Should -Throw '*oraschema.yaml*'
        }
    }

    It 'falta <Key> en el env file' -ForEach @(@{ Key = 'ORAHOST' }, @{ Key = 'ORASERVICE' }, @{ Key = 'ORAUSER' }, @{ Key = 'ORAPASSWORD' }) {
        InModuleScope macss-devops -Parameters @{ Key = $Key } {
            $vars = @{ ORAHOST = 'h'; ORASERVICE = 's'; ORAUSER = 'u'; ORAPASSWORD = 'p' }
            $vars.Remove($Key)
            { Resolve-OraSchemaTarget -EnvVars $vars -EnvFile '.env.uat' } | Should -Throw "*.env.uat*$Key*"
        }
    }

    It 'el puerto por omisión es 1521' {
        InModuleScope macss-devops {
            (Resolve-OraSchemaTarget -EnvVars @{ ORAHOST = 'h'; ORASERVICE = 's'; ORAUSER = 'u'; ORAPASSWORD = 'p' } -EnvFile '.env').Label | Should -Be 'h:1521/s'
        }
    }

    It 'la contraseña se tapa sin importar mayúsculas' {
        InModuleScope macss-devops { Hide-OraSchemaSecret -Text 'fallo con SECRETO y secreto' -Secret 'Secreto' | Should -Be 'fallo con *** y ***' }
    }
}

Describe 'Invoke-OraSchema: decisiones del ADR 0025 que el código debe sostener' {

    BeforeAll {
        $script:sources = 'Functions/Invoke-OraSchema.ps1', 'Private/OraSchemaHelpers.ps1' | ForEach-Object {
            Get-Content (Join-Path $PSScriptRoot "../$_") -Raw -Encoding UTF8
        }
    }

    It 'no invoca DBMS_METADATA_DIFF (su uso exige una licencia aparte)' {
        # Nombrarlo se admite (la ayuda explica por qué no se usa); invocarlo no: toda
        # llamada al paquete lleva un punto después del nombre.
        ($script:sources -join "`n") | Should -Not -Match '(?i)dbms_metadata_diff\s*\.'
    }

    It 'un borrado nunca lleva PURGE, CASCADE ni FORCE: Oracle decide si se puede' {
        ($script:sources -join "`n") | Should -Not -Match '(?i)\bDROP\b[^\n]*\b(PURGE|CASCADE|FORCE)\b'
    }

    It 'borrar lo que sobra y detenerse ante la pérdida de datos son el comportamiento por omisión' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("ora-cfg-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $dir 'app') -Force | Out-Null
        try {
            $read = { param($Yaml) [IO.File]::WriteAllText((Join-Path $dir 'oraschema.yaml'), $Yaml); InModuleScope macss-devops -Parameters @{ Dir = $dir } { Push-Location $Dir; try { Read-OraSchemaConfig } finally { Pop-Location } } }
            $c = & $read "schemas:`n  - name: APP`n    path: app`n"
            $c.drop_objects_not_in_source | Should -BeTrue
            $c.block_on_data_loss | Should -BeTrue
            $c = & $read "schemas:`n  - name: APP`n    path: app`ndrop_objects_not_in_source: false`nblock_on_data_loss: false`n"
            $c.drop_objects_not_in_source | Should -BeFalse
            $c.block_on_data_loss | Should -BeFalse
            { & $read "schemas:`n  - name: APP`n    path: app`nblock_on_data_loss: quizas`n" } | Should -Throw "*'block_on_data_loss'*true o false*"
        }
        finally { Remove-Item -LiteralPath $dir -Recurse -Force }
    }

    It 'la pérdida de datos se pregunta al servidor: filas en la tabla, valores en la columna' {
        InModuleScope macss-devops {
            $script:asked = New-Object System.Collections.Generic.List[string]
            Mock Invoke-OraSchemaQuery {
                $script:asked.Add($Sql)
                $rows = New-Object 'System.Collections.Generic.List[object[]]'
                if ($Sql -match '"LLENA"') { $rows.Add(@(1)) }
                , $rows
            }
            $step = { param($Kind, $Name, $Data, $Action = 'borrar') [pscustomobject]@{ Kind = $Kind; Name = $Name; Action = $Action; Data = $Data } }
            $steps = @(
                (& $step 'TABLE' 'LLENA' @{ Table = 'LLENA' }), (& $step 'TABLE' 'VACIA' @{ Table = 'VACIA' })
                (& $step 'COLUMN' 'LLENA.C' @{ Table = 'LLENA'; Column = 'C' }), (& $step 'COLUMN' 'VACIA.C' @{ Table = 'VACIA'; Column = 'C' })
                (& $step 'VIEW' 'V' $null), (& $step 'TABLE' 'NUEVA' $null 'crear')
            )
            $loss = Get-OraSchemaDataLoss -Connection 'x' -Schema 'APP' -Steps $steps
            $loss | Should -Be @('tabla LLENA: tiene filas', 'columna LLENA.C: tiene valores')
            $script:asked.Count | Should -Be 4
            $script:asked | Should -Contain 'select 1 from "APP"."LLENA" where "C" is not null and rownum = 1'
            $script:asked | Should -Contain 'select 1 from "APP"."VACIA" where rownum = 1'
        }
    }
}
