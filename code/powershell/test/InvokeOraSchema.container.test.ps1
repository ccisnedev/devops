<#
.SYNOPSIS
ADR 0025: prueba de punta a punta de Invoke-OraSchema contra un Oracle 11g real en contenedor.

.DESCRIPTION
Demuestra el ciclo declarativo completo, no solo la comparación en memoria. Los escenarios
siguen los de los dos cmdlets hermanos (sqlpackage con DropObjectsNotInSource y
BlockOnPossibleDataLoss; pgschema, que borra y lista el riesgo):

  Crear        -Apply sobre el esquema vacío crea todo y queda válido; el plan siguiente sale vacío.
  Modificar    columna nueva, tipo, índice, tabla con llave foránea, secuencia, cuerpo de
               paquete, vista, trigger: -Plan los muestra sin tocar nada y -Apply los aplica.
  Borrar       lo creado por fuera (tabla, columna, índice, constraint, llave foránea,
               secuencia, vista, sinónimo, función, paquete, trigger, comentario) se borra.
  Datos        una tabla con filas o una columna con valores detiene -Apply; con
               block_on_data_loss: false se aplica. La tabla queda en la papelera de Oracle.
  Conservar    con drop_objects_not_in_source: false lo que sobra se informa y se queda.
  Recrear      índice, check y llave foránea cuya definición cambió: DROP y CREATE.
  Manual       una llave primaria referenciada que cambia impide aplicar.
  Deriva       un objeto modificado por fuera vuelve a lo que dice el repositorio.
  Retirar      quitar archivos del repositorio borra esos objetos.
  Dependencia  vista sobre vista e índice sobre función, nuevos en el mismo plan; quitar una
               función que una vista usa hace fallar la verificación.
  Rechazo      Oracle rechaza un paso (reducir una columna que un índice sobre función usa,
               NOT NULL con nulos): se dice cuál y
               cuántos quedaron aplicados, y repetir la orden con el archivo corregido retoma.
  Compilación  un cuerpo de paquete que no compila hace fallar la verificación.
  Destino      -EnvFile elige el servidor; una clave incorrecta falla sin mostrarla;
               ORASCHEMA en el env file se rechaza.
El estado de la base se comprueba con sqlplus dentro del contenedor, no con el driver del
cmdlet: así la prueba no depende de lo que prueba.

Opt-in: no lo descubre la corrida de Pester de CI (como los demás *.container.test.*).

.PARAMETER ModulePath
Ruta a macss-devops.psd1. Por omisión, relativa a este script.

.NOTES
Requiere: docker y PowerShell 7.4 o superior. Usa el puerto 15211 del host.
La imagen es la variante "full": la "slim" no trae completo el diccionario.
#>
[CmdletBinding()]
param(
    [string]$ModulePath = (Join-Path $PSScriptRoot '..\macss-devops.psd1')
)

$ErrorActionPreference = 'Stop'
$CONTAINER = 'macss-oratest'
$IMAGE     = 'gvenzl/oracle-xe:11-full'
$PORT      = 15211
$SYS_PW    = 'Prueba-2026'      # solo para la prueba; contenedor desechable
$APP_PW    = 'App-2026'
$workDir   = Join-Path ([IO.Path]::GetTempPath()) "oraschema-ctr-$([guid]::NewGuid().ToString('N').Substring(0,8))"

function Fail($msg) { Write-Host "FAIL: $msg" -ForegroundColor Red; throw $msg }
function Step($msg) { Write-Host "==> $msg" -ForegroundColor Cyan }
function Ok($msg)   { Write-Host "    OK: $msg" -ForegroundColor Green }

function Invoke-Sqlplus([string]$Sql, [string]$User = 'system', [string]$Password = $SYS_PW) {
    $script = "set heading off feedback off pagesize 0 linesize 300 trimspool on`nwhenever sqlerror exit 1`n$Sql`nexit`n"
    $out = $script | docker exec -i $CONTAINER sqlplus -S -L "$User/$Password@//localhost:1521/XE" 2>&1
    return (@($out) -join "`n").Trim()
}
function Get-Scalar([string]$Sql) { return (Invoke-Sqlplus -Sql "$Sql;" -User 'app' -Password $APP_PW) }

function Set-Source([string]$Relative, [string]$Text) {
    $path = Join-Path (Join-Path $workDir 'app') $Relative
    New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
    [IO.File]::WriteAllText($path, $Text.Replace("`r`n", "`n"))
}
# Ejecuta el cmdlet y devuelve todo lo que mostró; si lanza, devuelve el mensaje con la marca THROW.
function Invoke-Ora([string[]]$Mode, [string]$EnvFile) {
    Push-Location $workDir
    try {
        $params = @{}
        if ($EnvFile) { $params.EnvFile = $EnvFile }
        foreach ($m in $Mode) { $params[$m] = $true }
        $shown = New-Object System.Collections.Generic.List[string]
        try { Invoke-OraSchema @params 6>&1 | ForEach-Object { $shown.Add("$_") }; return ($shown -join "`n") }
        catch { return "THROW: $($_.Exception.Message)`n" + ($shown -join "`n") }
    }
    finally { Pop-Location }
}
function Remove-Source([string[]]$Relative) {
    foreach ($r in $Relative) { Remove-Item -LiteralPath (Join-Path (Join-Path $workDir 'app') $r) -Force }
}
function Set-Config([string]$Extra = '') {
    [IO.File]::WriteAllText((Join-Path $workDir 'oraschema.yaml'), "schemas:`n  - name: APP`n    path: app`nlock_timeout: 5`n$Extra")
}
function Invoke-AppSql([string]$Sql) { $null = Invoke-Sqlplus -User 'app' -Password $APP_PW -Sql $Sql }
function Assert-Scalar([string]$Sql, [string]$Expected, [string]$What) {
    $got = Get-Scalar $Sql
    if ($got -ne $Expected) { Fail "$What (se esperaba '$Expected' y hay '$got')." }
}
function Assert-NoMatch([string]$Text, [string]$Pattern, [string]$What) {
    if ($Text -match $Pattern) { Write-Host $Text; Fail "$What (no se esperaba '$Pattern')." }
}
function Assert-Match([string]$Text, [string]$Pattern, [string]$What) {
    if ($Text -notmatch $Pattern) { Write-Host $Text; Fail "$What (se esperaba '$Pattern')." }
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { Fail "Falta 'docker' en el PATH." }
if ($PSVersionTable.PSVersion.Major -lt 7) { Fail 'Esta prueba necesita PowerShell 7.4 o superior.' }

try {
    # ── 1. Oracle 11g y un esquema vacío ───────────────────────────────────
    docker rm -f $CONTAINER 2>$null | Out-Null
    Step "Arrancando Oracle XE 11g (localhost:$PORT)..."
    docker run -d --name $CONTAINER -p "${PORT}:1521" -e "ORACLE_PASSWORD=$SYS_PW" $IMAGE | Out-Null
    $ready = $false
    foreach ($i in 1..60) {
        Start-Sleep -Seconds 3
        try { if ((Invoke-Sqlplus -Sql "select 'LISTO' from dual;") -match 'LISTO') { $ready = $true; break } } catch { }
    }
    if (-not $ready) { docker logs --tail 20 $CONTAINER; Fail 'Oracle no quedó listo.' }
    $null = Invoke-Sqlplus -Sql "create user app identified by `"$APP_PW`" default tablespace users quota unlimited on users;`ngrant connect, resource, create view, create synonym to app;"
    Ok 'Oracle listo y esquema APP creado, vacío.'

    # ── 2. El repositorio ──────────────────────────────────────────────────
    New-Item -ItemType Directory -Path $workDir -Force | Out-Null
    Set-Config
    [IO.File]::WriteAllText((Join-Path $workDir '.env'), "ORAHOST=localhost`nORAPORT=$PORT`nORASERVICE=XE`nORAUSER=app`nORAPASSWORD=$APP_PW`n")

    $cliente = @'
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

COMMENT ON TABLE "APP"."CLIENTE" IS 'Clientes; el punto y coma va dentro del texto';
COMMENT ON COLUMN "APP"."CLIENTE"."ESTADO" IS 'A activo, I inactivo';
'@
    Set-Source 'tables/cliente.sql' $cliente
    Set-Source 'tables/pedido.sql' @'
CREATE TABLE "APP"."PEDIDO"
   (	"ID" NUMBER(18,0) NOT NULL ENABLE,
	"IDCLIENTE" NUMBER(18,0) NOT NULL ENABLE,
	"MONTO" NUMBER(14,2),
	"FECHA" DATE DEFAULT SYSDATE,
	 CONSTRAINT "PK_PEDIDO" PRIMARY KEY ("ID")
  USING INDEX  ENABLE
   ) ;
'@
    Set-Source 'foreign_keys/pedido.sql' @'
ALTER TABLE "APP"."PEDIDO" ADD CONSTRAINT "FK_PEDIDO_CLIENTE" FOREIGN KEY ("IDCLIENTE")
	  REFERENCES "APP"."CLIENTE" ("ID") ENABLE;
'@
    Set-Source 'sequences/seq_pedido.sql' 'CREATE SEQUENCE  "APP"."SEQ_PEDIDO"  MINVALUE 1 MAXVALUE 999999999999 INCREMENT BY 1 CACHE 20 NOORDER  NOCYCLE ;'
    # Una "/" sola en una línea (una división) no termina la vista.
    $vista = @'
CREATE OR REPLACE FORCE VIEW "APP"."V_PEDIDO" ("ID", "MITAD") AS
  select id, monto
/
2 mitad from pedido;
'@
    Set-Source 'views/v_pedido.sql' $vista
    Set-Source 'types/t_lista.tps' "CREATE OR REPLACE TYPE `"APP`".`"T_LISTA`" IS TABLE OF INTEGER;`n/`n"
    Set-Source 'synonyms/s_cliente.sql' 'CREATE OR REPLACE SYNONYM "APP"."S_CLIENTE" FOR "APP"."CLIENTE";'
    Set-Source 'packages/pkg_cliente.pks' @'
CREATE OR REPLACE PACKAGE "APP"."PKG_CLIENTE" IS
  FUNCTION nombre(p_id NUMBER) RETURN VARCHAR2;
END pkg_cliente;
/
'@
    $cuerpo = @'
CREATE OR REPLACE PACKAGE BODY "APP"."PKG_CLIENTE" IS
  FUNCTION nombre(p_id NUMBER) RETURN VARCHAR2 IS
    l_nombre cliente.nombre%TYPE;
  BEGIN
    SELECT nombre INTO l_nombre FROM cliente WHERE id = p_id;
    RETURN l_nombre;
  END;
END pkg_cliente;
/
'@
    Set-Source 'packages/pkg_cliente.pkb' $cuerpo
    # Escrito a mano: minúsculas, sin comillas y sin esquema.
    Set-Source 'functions/f_doble.sql' "-- duplica un número`ncreate or replace function f_doble(p number) return number is`nbegin`n  return p * 2;`nend;`n/`n"
    $trigger = @'
CREATE OR REPLACE TRIGGER "APP"."TRG_PEDIDO"
BEFORE INSERT ON pedido
FOR EACH ROW
BEGIN
  SELECT seq_pedido.NEXTVAL INTO :NEW.id FROM dual;
END;
/
ALTER TRIGGER "APP"."TRG_PEDIDO" ENABLE;
'@
    Set-Source 'triggers/trg_pedido.sql' $trigger

    Import-Module $ModulePath -Force

    # ── 3. Primer -Apply: crea todo ────────────────────────────────────────
    Step 'APPLY sobre el esquema vacío'
    $out = Invoke-Ora 'Apply', 'AutoApprove'
    Assert-Match $out 'Aplicado y verificado: APP' 'El primer -Apply no terminó verificado'
    $n = Get-Scalar "select count(*) from user_objects where object_type in ('TABLE','VIEW','SEQUENCE','PACKAGE','PACKAGE BODY','FUNCTION','TRIGGER','TYPE','SYNONYM') and status = 'VALID'"
    if ($n -ne '10') { Fail "Se esperaban 10 objetos válidos en APP y hay '$n'." }
    if ((Get-Scalar "select count(*) from user_constraints where constraint_name in ('PK_CLIENTE','CK_CLIENTE_ESTADO','FK_PEDIDO_CLIENTE')") -ne '3') { Fail 'Faltan constraints.' }
    Ok '10 objetos creados y válidos, con sus constraints.'

    Step 'PLAN inmediato: sin cambios'
    Assert-Match (Invoke-Ora 'Plan') 'Sin cambios: la base ya coincide' 'El plan posterior al primer -Apply no salió vacío'
    Ok 'La comparación no inventa diferencias.'

    # ── 4. Cambios declarados en los archivos ──────────────────────────────
    Step 'Cambios en el repositorio: -Plan los muestra y -Apply los aplica'
    $cliente2 = $cliente.Replace('"NOMBRE" VARCHAR2(60)', '"NOMBRE" VARCHAR2(200)').Replace("`"ESTADO`" VARCHAR2(1) DEFAULT 'A',", "`"ESTADO`" VARCHAR2(1) DEFAULT 'A',`n`t`"CORREO`" VARCHAR2(120),")
    if ($cliente2 -notmatch 'VARCHAR2\(200\)' -or $cliente2 -notmatch 'CORREO') { Fail 'La prueba no pudo editar cliente.sql.' }
    $cliente2 += "`nCREATE UNIQUE INDEX `"APP`".`"UX_CLIENTE_CORREO`" ON `"APP`".`"CLIENTE`" (LOWER(`"CORREO`"));`n"
    Set-Source 'tables/cliente.sql' $cliente2
    Set-Source 'tables/nota.sql' "CREATE TABLE `"APP`".`"NOTA`" (`"ID`" NUMBER(18,0), `"IDPEDIDO`" NUMBER(18,0) NOT NULL, `"TEXTO`" VARCHAR2(400), CONSTRAINT `"PK_NOTA`" PRIMARY KEY (`"ID`"));"
    Set-Source 'foreign_keys/nota.sql' 'ALTER TABLE "APP"."NOTA" ADD CONSTRAINT "FK_NOTA_PEDIDO" FOREIGN KEY ("IDPEDIDO") REFERENCES "APP"."PEDIDO" ("ID") ON DELETE CASCADE ENABLE;'
    Set-Source 'sequences/seq_pedido.sql' 'CREATE SEQUENCE  "APP"."SEQ_PEDIDO"  MINVALUE 1 MAXVALUE 999999999999 INCREMENT BY 5 CACHE 20 NOORDER  NOCYCLE ;'
    Set-Source 'packages/pkg_cliente.pkb' $cuerpo.Replace('RETURN l_nombre;', 'RETURN UPPER(l_nombre);')
    Set-Source 'views/v_pedido.sql' $vista.Replace('2 mitad', '4 mitad')
    Set-Source 'triggers/trg_pedido.sql' $trigger.Replace('"TRG_PEDIDO" ENABLE;', '"TRG_PEDIDO" DISABLE;')

    $plan = Invoke-Ora 'Plan'
    foreach ($expected in 'agregar\s+column\s+CLIENTE\.CORREO', 'modificar\s+column\s+CLIENTE\.NOMBRE', 'crear\s+index\s+UX_CLIENTE_CORREO',
        'crear\s+table\s+NOTA', 'agregar\s+foreign key\s+FK_NOTA_PEDIDO', 'modificar\s+sequence\s+SEQ_PEDIDO', 'reemplazar\s+package body\s+PKG_CLIENTE',
        'reemplazar\s+view\s+V_PEDIDO', 'deshabilitar\s+trigger\s+TRG_PEDIDO', 'Plan: 9 paso', 'Pasos de riesgo') {
        Assert-Match $plan $expected 'El plan no muestra un cambio declarado'
    }
    if ((Get-Scalar "select count(*) from user_tables where table_name = 'NOTA'") -ne '0') { Fail '-Plan modificó la base.' }
    Ok '-Plan muestra los 9 pasos y no modifica nada.'

    $out = Invoke-Ora 'Apply', 'AutoApprove'
    Assert-Match $out 'Aplicado y verificado: APP' 'El segundo -Apply no terminó verificado'
    $state = Get-Scalar "select (select data_length from user_tab_columns where table_name='CLIENTE' and column_name='NOMBRE') || '/' || (select count(*) from user_tab_columns where table_name='CLIENTE' and column_name='CORREO') || '/' || (select increment_by from user_sequences where sequence_name='SEQ_PEDIDO') || '/' || (select status from user_triggers where trigger_name='TRG_PEDIDO') || '/' || (select delete_rule from user_constraints where constraint_name='FK_NOTA_PEDIDO') from dual"
    if ($state -ne '200/1/5/DISABLED/CASCADE') { Fail "Estado inesperado tras aplicar: '$state'." }
    Assert-Match (Invoke-Ora 'Plan') 'Sin cambios: la base ya coincide' 'El plan posterior al segundo -Apply no salió vacío'
    Ok 'Aplicado; el estado de la base es el declarado y el plan vuelve a salir vacío.'

    # ── 5. Lo que está en el servidor y no en el repositorio se borra ──────
    Step 'BORRAR: objetos creados por fuera, sin datos'
    Invoke-AppSql @"
create table a_suelta_padre (id number constraint pk_suelta_padre primary key);
create table suelta (id number constraint pk_suelta primary key, idcliente number, idpadre number constraint fk_suelta_padre references a_suelta_padre (id));
create index ix_suelta on suelta (idcliente);
alter table suelta add constraint fk_suelta foreign key (idcliente) references cliente (id);
create sequence seq_suelta;
create view v_suelta as select id from suelta;
create function f_suelta return number is begin return 1; end;
/
create package pkg_suelto is procedure p; end;
/
create package body pkg_suelto is procedure p is begin null; end; end;
/
create synonym s_suelto for cliente;
create trigger trg_suelto before insert on cliente begin null; end;
/
alter table cliente add sobra number;
alter table cliente add constraint ck_cliente_sobra check (sobra > 0);
create index ix_cliente_estado on cliente (estado);
comment on column cliente.nombre is 'puesto por fuera';
"@
    $plan = Invoke-Ora 'Plan'
    foreach ($expected in 'borrar\s+table\s+SUELTA', 'borrar\s+table\s+A_SUELTA_PADRE', 'borrar\s+foreign key\s+FK_SUELTA_PADRE', 'borrar\s+sequence\s+SEQ_SUELTA', 'borrar\s+view\s+V_SUELTA', 'borrar\s+function\s+F_SUELTA',
        'borrar\s+package\s+PKG_SUELTO', 'borrar\s+synonym\s+S_SUELTO', 'borrar\s+trigger\s+TRG_SUELTO', 'borrar\s+column\s+CLIENTE\.SOBRA',
        'borrar\s+index\s+IX_CLIENTE_ESTADO', 'borrar\s+constraint\s+CLIENTE\.CK_CLIENTE_SOBRA', 'borrar\s+comment\s+CLIENTE\.NOMBRE',
        'Plan: 13 paso\(s\): 13 borrar', 'Pasos de riesgo \(12\)') {
        Assert-Match $plan $expected 'El plan no muestra un borrado'
    }
    # Lo que se va con su dueño no tiene paso propio. La llave hacia A_SUELTA_PADRE sí: esa tabla
    # se borra antes que SUELTA y Oracle no la deja borrar mientras la llave exista.
    Assert-NoMatch $plan 'package body\s+PKG_SUELTO|index\s+IX_SUELTA|FK_SUELTA\b|PK_SUELTA|PÉRDIDA DE DATOS' 'El plan trae un paso de más'
    Assert-Scalar "select count(*) from user_tables where table_name = 'SUELTA'" '1' '-Plan borró la tabla'
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') 'Aplicado y verificado: APP' 'No se aplicaron los borrados'
    Assert-Scalar "select count(*) from user_objects where object_name in ('SUELTA','A_SUELTA_PADRE','IX_SUELTA','SEQ_SUELTA','V_SUELTA','F_SUELTA','PKG_SUELTO','S_SUELTO','TRG_SUELTO','IX_CLIENTE_ESTADO')" '0' 'Quedaron objetos sin borrar'
    Assert-Scalar "select (select count(*) from user_tab_columns where table_name='CLIENTE' and column_name='SOBRA') + (select count(*) from user_constraints where constraint_name in ('CK_CLIENTE_SOBRA','FK_SUELTA')) + (select count(*) from user_col_comments where table_name='CLIENTE' and column_name='NOMBRE' and comments is not null) from dual" '0' 'Quedaron la columna, un constraint o el comentario'
    Assert-Scalar "select count(*) from user_objects where status <> 'VALID'" '0' 'Los borrados dejaron objetos inválidos'
    Assert-Match (Invoke-Ora 'Plan') 'Sin cambios: la base ya coincide' 'El plan no sale vacío tras borrar'
    Ok '13 borrados aplicados; lo que pertenece a la tabla o al paquete se fue con ellos.'

    Step 'DATOS: una tabla con filas y una columna con valores detienen -Apply'
    Invoke-AppSql @"
create table con_datos (id number);
insert into con_datos values (1);
alter table cliente add nota_vieja varchar2(10);
insert into cliente (id, nombre, nota_vieja) values (1, 'Ana', 'x');
commit;
"@
    $plan = Invoke-Ora 'Plan'
    Assert-Match $plan 'PÉRDIDA DE DATOS \(2\)\. Impiden aplicar' 'El plan no avisa de la pérdida de datos'
    Assert-Match $plan 'tabla CON_DATOS: tiene filas' 'El plan no nombra la tabla con filas'
    Assert-Match $plan 'columna CLIENTE\.NOTA_VIEJA: tiene valores' 'El plan no nombra la columna con valores'
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') '^THROW: El plan borra tablas o columnas con datos.*No se aplicó nada' '-Apply no se detuvo ante la pérdida de datos'
    Assert-Scalar "select (select count(*) from con_datos) || '/' || (select nota_vieja from cliente where id = 1) from dual" '1/x' 'Se perdieron datos pese al bloqueo'
    Ok 'Bloqueado: no se aplicó nada y los datos siguen.'

    Step 'DATOS: con block_on_data_loss: false se aplica, y la tabla queda en la papelera'
    Set-Config "block_on_data_loss: false`n"
    $out = Invoke-Ora 'Apply', 'AutoApprove'
    Assert-Match $out 'PÉRDIDA DE DATOS \(2\)\. Se aplican' 'El plan no dice que la pérdida se aplica'
    Assert-Match $out 'Aplicado y verificado: APP' 'No se aplicó con block_on_data_loss: false'
    Assert-Scalar "select (select count(*) from user_tables where table_name='CON_DATOS') || '/' || (select count(*) from user_tab_columns where table_name='CLIENTE' and column_name='NOTA_VIEJA') || '/' || (select count(*) from cliente) from dual" '0/0/1' 'El borrado con datos no quedó como se esperaba'
    Assert-Scalar "select count(*) from user_recyclebin where original_name = 'CON_DATOS' and type = 'TABLE'" '1' 'La tabla borrada no está en la papelera (el DROP no debe llevar PURGE)'
    Set-Config
    Assert-Match (Invoke-Ora 'Plan') 'Sin cambios: la base ya coincide' 'Lo que está en la papelera no debe aparecer en el plan'
    Ok 'Aplicado; la fila de CLIENTE sigue y CON_DATOS se puede recuperar con FLASHBACK TABLE.'

    Step 'CONSERVAR: con drop_objects_not_in_source: false lo que sobra se informa y se queda'
    Invoke-AppSql 'create table suelta2 (id number);'
    Set-Config "drop_objects_not_in_source: false`n"
    $plan = Invoke-Ora 'Plan'
    Assert-Match $plan 'En el servidor y no en el repositorio \(1\)[\s\S]*tabla SUELTA2' 'El plan no informa la tabla creada por fuera'
    Assert-NoMatch $plan 'borrar' 'El plan borra pese a drop_objects_not_in_source: false'
    $null = Invoke-Ora 'Apply', 'AutoApprove'
    Assert-Scalar "select count(*) from user_tables where table_name = 'SUELTA2'" '1' 'La tabla se borró pese a drop_objects_not_in_source: false'
    Set-Config
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') 'Aplicado y verificado: APP' 'No se borró al volver al comportamiento por omisión'
    Assert-Scalar "select count(*) from user_tables where table_name = 'SUELTA2'" '0' 'La tabla sigue tras volver al comportamiento por omisión'
    Ok 'Con false se informa y se queda; por omisión se borra.'
    # ── 5b. Objetos nuevos que dependen entre sí ───────────────────────────
    Step 'Una vista sobre otra, y un índice sobre una función, todos nuevos en el mismo plan'
    Set-Source 'functions/f_nueva.sql' "create or replace function f_nueva(p varchar2) return varchar2 deterministic is`nbegin`n  return upper(p);`nend;`n/`n"
    # A_SOBRE_Z se ordena antes que Z_BASE, de la que depende, y no lleva FORCE.
    Set-Source 'views/a_sobre_z.sql' 'CREATE OR REPLACE VIEW "APP"."A_SOBRE_Z" ("ID", "N") AS select id, n from z_base;'
    Set-Source 'views/z_base.sql' 'CREATE OR REPLACE VIEW "APP"."Z_BASE" ("ID", "N") AS select id, f_nueva(nombre) n from cliente;'
    Set-Source 'indexes/ixf_cliente.sql' 'create index ixf_cliente on cliente (f_nueva(nombre));'
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') 'Aplicado y verificado: APP' 'No se aplicaron objetos nuevos que dependen entre sí'
    if ((Get-Scalar "select count(*) from user_objects where object_name in ('F_NUEVA','A_SOBRE_Z','Z_BASE','IXF_CLIENTE') and status = 'VALID'") -ne '4') { Fail 'Los objetos dependientes no quedaron válidos.' }
    Assert-Match (Invoke-Ora 'Plan') 'Sin cambios: la base ya coincide' 'El plan no sale vacío tras crear el índice sobre una función escrito a mano'
    Ok 'Creados en un orden que funciona; el índice escrito sin comillas coincide con el diccionario.'

    # ── 5c. Estado de un trigger cambiado por fuera ────────────────────────
    Step 'Un trigger deshabilitado por fuera no pasa por "sin cambios"'
    Set-Source 'triggers/trg_pedido.sql' ($trigger -replace 'ALTER TRIGGER[^\n]*\n?', '')
    Assert-Match (Invoke-Ora 'Plan') 'habilitar\s+trigger\s+TRG_PEDIDO' 'El plan no ve el trigger deshabilitado cuando el archivo no declara su estado'
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') 'Aplicado y verificado: APP' 'No se pudo habilitar el trigger'
    if ((Get-Scalar "select status from user_triggers where trigger_name='TRG_PEDIDO'") -ne 'ENABLED') { Fail 'El trigger no quedó habilitado.' }
    Ok 'Sin ALTER TRIGGER en el archivo, el trigger se declara habilitado y el plan lo corrige.'

    # ── 6. Definiciones que cambian: se recrean ────────────────────────────
    Step 'RECREAR: índice, check y llave foránea con otra definición'
    $cliente3 = $cliente2.Replace('ON "APP"."CLIENTE" ("NOMBRE")', 'ON "APP"."CLIENTE" ("NOMBRE", "ESTADO")').Replace("CHECK (ESTADO IN ('A', 'I'))", "CHECK (ESTADO IN ('A', 'I', 'B'))")
    if ($cliente3 -notmatch '"NOMBRE", "ESTADO"' -or $cliente3 -notmatch "'B'") { Fail 'La prueba no pudo editar cliente.sql.' }
    Set-Source 'tables/cliente.sql' $cliente3
    Set-Source 'foreign_keys/nota.sql' 'ALTER TABLE "APP"."NOTA" ADD CONSTRAINT "FK_NOTA_PEDIDO" FOREIGN KEY ("IDPEDIDO") REFERENCES "APP"."PEDIDO" ("ID") ENABLE;'
    $plan = Invoke-Ora 'Plan'
    foreach ($expected in 'borrar\s+index\s+IX_CLIENTE_NOMBRE', 'crear\s+index\s+IX_CLIENTE_NOMBRE', 'borrar\s+constraint\s+CLIENTE\.CK_CLIENTE_ESTADO',
        'agregar\s+constraint\s+CLIENTE\.CK_CLIENTE_ESTADO', 'borrar\s+foreign key\s+FK_NOTA_PEDIDO', 'agregar\s+foreign key\s+FK_NOTA_PEDIDO', 'Plan: 6 paso') {
        Assert-Match $plan $expected 'El plan no recrea una definición que cambió'
    }
    Assert-NoMatch $plan 'script manual' 'Un cambio que se puede recrear salió como manual'
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') 'Aplicado y verificado: APP' 'No se recrearon las definiciones'
    Assert-Scalar "select (select count(*) from user_ind_columns where index_name='IX_CLIENTE_NOMBRE') || '/' || (select delete_rule from user_constraints where constraint_name='FK_NOTA_PEDIDO') from dual" '2/NO ACTION' 'Las definiciones no quedaron como el repositorio'
    Invoke-AppSql "update cliente set estado = 'B' where id = 1;`ncommit;"
    Ok 'Borrados y creados de nuevo con la definición del repositorio.'

    Step 'MANUAL: una llave primaria referenciada que cambia impide aplicar'
    Set-Source 'tables/cliente.sql' $cliente3.Replace('PRIMARY KEY ("ID")', 'PRIMARY KEY ("ID", "NOMBRE")')
    Assert-Match (Invoke-Ora 'Plan') 'requieren un script manual \(1\)[\s\S]*PK_CLIENTE' 'El plan no marca la llave primaria como diferencia manual'
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') '^THROW: .*script manual.*No se aplicó nada' '-Apply no se detuvo ante una diferencia manual'
    Set-Source 'tables/cliente.sql' $cliente3
    Assert-Match (Invoke-Ora 'Plan') 'Sin cambios: la base ya coincide' 'El plan no sale vacío al restaurar el archivo'
    Ok '-Apply se detuvo sin aplicar nada.'

    # ── 6b. Deriva: lo cambiado por fuera vuelve al repositorio ────────────
    Step 'DERIVA: una función cambiada por fuera vuelve a lo que dice el repositorio'
    Invoke-AppSql "create or replace function f_doble(p number) return number is begin return p * 3; end;`n/"
    Assert-Scalar 'select f_doble(2) from dual' '6' 'No se pudo cambiar la función por fuera'
    Assert-Match (Invoke-Ora 'Plan') 'reemplazar\s+function\s+F_DOBLE' 'El plan no ve la función cambiada por fuera'
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') 'Aplicado y verificado: APP' 'No se restauró la función'
    Assert-Scalar 'select f_doble(2) from dual' '4' 'La función no volvió a la del repositorio'
    Ok 'Reemplazada por la del repositorio.'

    # ── 6c. Oracle rechaza un paso ─────────────────────────────────────────
    Step 'RECHAZO: un paso que Oracle rechaza deja dicho cuántos se aplicaron, y se retoma'
    # APODO se agrega (paso 1) y Oracle rechaza reducir NOMBRE (paso 2): tiene una fila con 'Ana' y,
    # antes que eso, un índice sobre una función que la usa (ORA-30556).
    $roto = $cliente3.Replace('"NOMBRE" VARCHAR2(200)', '"NOMBRE" VARCHAR2(2)').Replace("`t`"CORREO`" VARCHAR2(120),", "`t`"CORREO`" VARCHAR2(120),`n`t`"APODO`" VARCHAR2(30),")
    if ($roto -notmatch 'VARCHAR2\(2\)' -or $roto -notmatch 'APODO') { Fail 'La prueba no pudo editar cliente.sql.' }
    Set-Source 'tables/cliente.sql' $roto
    $out = Invoke-Ora 'Apply', 'AutoApprove'
    Assert-Match $out '^THROW: Falló un paso \(modificar column CLIENTE\.NOMBRE\): ORA-30556' 'El error no dice qué paso falló ni por qué'
    Assert-Match $out 'Pasos ya aplicados: 1 de 2' 'El error no dice cuántos pasos quedaron aplicados'
    Assert-Scalar "select count(*) from user_tab_columns where table_name='CLIENTE' and column_name='APODO'" '1' 'El paso anterior al fallo no quedó aplicado'
    $cliente4 = $roto.Replace('"NOMBRE" VARCHAR2(2)', '"NOMBRE" VARCHAR2(200)')
    Set-Source 'tables/cliente.sql' $cliente4
    Assert-Match (Invoke-Ora 'Plan') 'Sin cambios: la base ya coincide' 'Con el archivo corregido el plan debe salir vacío: lo aplicado antes del fallo ya está'
    # NOT NULL sobre una columna que tiene nulos.
    Set-Source 'tables/cliente.sql' $cliente4.Replace('"APODO" VARCHAR2(30),', '"APODO" VARCHAR2(30) NOT NULL ENABLE,')
    $plan = Invoke-Ora 'Plan'
    Assert-Match $plan 'pasa a NOT NULL: falla si hay filas con nulos' 'El plan no lista el NOT NULL como paso de riesgo'
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') '^THROW: Falló un paso \(modificar column CLIENTE\.APODO\): ORA-02296' 'Oracle debía rechazar el NOT NULL'
    Set-Source 'tables/cliente.sql' $cliente4
    Assert-Match (Invoke-Ora 'Plan') 'Sin cambios: la base ya coincide' 'El plan no sale vacío al restaurar el archivo'
    Ok 'ORA-30556 y ORA-02296 informados con el paso; lo aplicado antes del fallo se conserva.'

    # ── 6d. Quitar una función que otra vista usa ──────────────────────────
    Step 'DEPENDENCIA: quitar del repositorio una función que una vista usa hace fallar la verificación'
    Set-Source 'functions/f_base.sql' "create or replace function f_base return number is begin return 1; end;`n/`n"
    Set-Source 'views/v_usa_base.sql' 'CREATE OR REPLACE VIEW "APP"."V_USA_BASE" ("N") AS select f_base n from dual;'
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') 'Aplicado y verificado: APP' 'No se crearon la función y su vista'
    Remove-Source 'functions/f_base.sql'
    $out = Invoke-Ora 'Apply', 'AutoApprove'
    Assert-Match $out '^THROW: Se aplicó, pero la verificación encontró' 'Borrar una función en uso no hizo fallar la verificación'
    Assert-Match $out 'V_USA_BASE' 'La verificación no nombra la vista que quedó inválida'
    Remove-Source 'views/v_usa_base.sql'
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') 'Aplicado y verificado: APP' 'No se pudo terminar quitando también la vista'
    Ok 'La verificación nombra la vista inválida; quitando también la vista, queda consistente.'

    # ── 6e. Retirar del repositorio ────────────────────────────────────────
    Step 'RETIRAR: quitar archivos del repositorio borra esos objetos'
    Remove-Source 'tables/nota.sql', 'foreign_keys/nota.sql', 'views/a_sobre_z.sql', 'views/z_base.sql', 'indexes/ixf_cliente.sql', 'functions/f_nueva.sql',
        'synonyms/s_cliente.sql', 'types/t_lista.tps', 'packages/pkg_cliente.pkb'
    $cliente5 = ($cliente4 -replace '(?m)^\s*"CORREO"[^\n]*\n', '') -replace '(?m)^CREATE UNIQUE INDEX "APP"\."UX_CLIENTE_CORREO"[^\n]*\n', ''
    if ($cliente5 -match 'CORREO') { Fail 'La prueba no pudo quitar CORREO de cliente.sql.' }
    Set-Source 'tables/cliente.sql' $cliente5
    $plan = Invoke-Ora 'Plan'
    foreach ($expected in 'borrar\s+table\s+NOTA', 'borrar\s+view\s+A_SOBRE_Z', 'borrar\s+view\s+Z_BASE', 'borrar\s+index\s+IXF_CLIENTE', 'borrar\s+function\s+F_NUEVA',
        'borrar\s+synonym\s+S_CLIENTE', 'borrar\s+type\s+T_LISTA', 'borrar\s+package body\s+PKG_CLIENTE', 'borrar\s+column\s+CLIENTE\.CORREO', 'borrar\s+index\s+UX_CLIENTE_CORREO', 'Plan: 10 paso\(s\): 10 borrar') {
        Assert-Match $plan $expected 'El plan no borra un objeto retirado del repositorio'
    }
    # El índice sobre CORREO se borra antes que la columna; la llave foránea de NOTA se va con la tabla.
    Assert-NoMatch $plan 'FK_NOTA_PEDIDO|PK_NOTA|PÉRDIDA DE DATOS' 'El plan trae un paso de más'
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') 'Aplicado y verificado: APP' 'No se retiraron los objetos'
    Assert-Scalar "select count(*) from user_objects where object_name in ('NOTA','A_SOBRE_Z','Z_BASE','IXF_CLIENTE','F_NUEVA','S_CLIENTE','T_LISTA','UX_CLIENTE_CORREO') or (object_name = 'PKG_CLIENTE' and object_type = 'PACKAGE BODY')" '0' 'Quedaron objetos retirados del repositorio'
    Assert-Scalar "select count(*) from user_objects where object_name = 'PKG_CLIENTE' and object_type = 'PACKAGE' and status = 'VALID'" '1' 'La especificación del paquete debía quedar'
    Set-Source 'packages/pkg_cliente.pkb' $cuerpo
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') 'Aplicado y verificado: APP' 'No se pudo volver a crear el cuerpo del paquete'
    Ok '10 objetos retirados; el cuerpo del paquete se volvió a crear desde su archivo.'
    # ── 7. NEGATIVO: código que no compila ─────────────────────────────────
    Step 'NEGATIVO: un cuerpo de paquete que no compila hace fallar la verificación'
    Set-Source 'packages/pkg_cliente.pkb' $cuerpo.Replace('RETURN l_nombre;', 'RETURN columna_que_no_existe;')
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') '^THROW: Se aplicó, pero la verificación encontró' '-Apply dio por bueno un paquete inválido'
    # Ahora el cuerpo ya está inválido en la base: reemplazarlo por otro que tampoco compila
    # no puede pasar por "ya estaba inválido antes".
    Set-Source 'packages/pkg_cliente.pkb' $cuerpo.Replace('RETURN l_nombre;', 'RETURN otra_columna_que_no_existe;')
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') '^THROW: Se aplicó, pero la verificación encontró' '-Apply dio por bueno un paquete que ya estaba inválido y sigue sin compilar'
    Set-Source 'packages/pkg_cliente.pkb' $cuerpo
    Assert-Match (Invoke-Ora 'Apply', 'AutoApprove') 'Aplicado y verificado: APP' 'No se pudo corregir el paquete con un nuevo -Apply'
    Ok 'La verificación lo detectó y un -Apply con el archivo corregido lo dejó válido.'

    # ── 7b. El destino lo elige el env file ────────────────────────────────
    Step 'DESTINO: -EnvFile elige el servidor, y una clave incorrecta falla sin mostrarla'
    [IO.File]::WriteAllText((Join-Path $workDir '.env.muerto'), "ORAHOST=localhost`nORAPORT=15999`nORASERVICE=XE`nORAUSER=app`nORAPASSWORD=$APP_PW`n")
    Assert-Match (Invoke-Ora 'Plan' -EnvFile '.env.muerto') '^THROW: ' '-Plan contra un servidor que no existe no falló: -EnvFile no estaría eligiendo el destino'
    $mala = 'Clave-Equivocada-7391'
    [IO.File]::WriteAllText((Join-Path $workDir '.env.malaclave'), "ORAHOST=localhost`nORAPORT=$PORT`nORASERVICE=XE`nORAUSER=app`nORAPASSWORD=$mala`n")
    $out = Invoke-Ora 'Plan' -EnvFile '.env.malaclave'
    Assert-Match $out '^THROW: [\s\S]*ORA-01017' 'Una clave incorrecta debía fallar con ORA-01017'
    Assert-NoMatch $out ([regex]::Escape($mala)) 'El error muestra la clave'
    Assert-Match (Invoke-Ora 'Plan') 'Sin cambios: la base ya coincide' 'El env file por omisión dejó de funcionar'
    Ok 'Servidor inexistente y clave incorrecta fallan; la clave no aparece en el error.'

    # ── 8. NEGATIVO: el esquema no viene del env file ──────────────────────
    Step 'NEGATIVO: ORASCHEMA en el env file se rechaza'
    Add-Content -LiteralPath (Join-Path $workDir '.env') -Value 'ORASCHEMA=OTRO'
    Assert-Match (Invoke-Ora 'Plan') '^THROW: .*ORASCHEMA.*oraschema\.yaml' 'Se aceptó el esquema desde el env file'
    Ok 'Rechazado: el esquema es identidad del proyecto.'

    Write-Host "`nPASS: Invoke-OraSchema validado de punta a punta contra Oracle 11g en contenedor." -ForegroundColor Green
}
finally {
    docker rm -f $CONTAINER 2>$null | Out-Null
    Remove-Item -Recurse -Force $workDir -ErrorAction SilentlyContinue
}
