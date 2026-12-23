# Invoke-OraSchema

Despliega un esquema de Oracle de forma declarativa: los archivos del repositorio dicen cómo
debe quedar el esquema, y el cmdlet lo compara con el diccionario del servidor, muestra el plan
y lo aplica. Hace lo mismo a mano y en CI; lo único que cambia entre ambientes es el env file.
Sirve desde Oracle 11.2. Las decisiones de diseño están en el ADR 0025.

## Uso

Desde la carpeta de la base (la que contiene `oraschema.yaml`, por ejemplo `code/db`):

```powershell
Invoke-OraSchema -Init                                   # genera los archivos del proyecto
Invoke-OraSchema -Plan  -EnvFile .env.uat                # qué cambiaría; no modifica nada
Invoke-OraSchema -Apply -EnvFile .env.uat                # aplica, pide confirmación
Invoke-OraSchema -Apply -EnvFile .env.uat -AutoApprove   # sin confirmación (CI)
Invoke-OraSchema -Plan  -Schema <esquema>                # limita a un esquema
```

| Modo | Qué hace | `-AutoApprove` | `-Schema` | `-EnvFile` |
|---|---|---|---|---|
| `-Init` | Copia al directorio actual las plantillas, sin sobrescribir. No toca la red. | no | no | no |
| `-Plan` | Muestra el plan de cada esquema. Es el modo por omisión. Solo lee. | no | sí | sí |
| `-Apply` | Muestra el mismo plan, pide confirmación, aplica y verifica. | sí | sí | sí |

Los modos son excluyentes.

## Requisitos

- **PowerShell 7.4 o superior** (`pwsh`). El driver de Oracle es para .NET 8 en adelante.
- Módulo `powershell-yaml`.
- Salida a nuget.org la primera vez, para descargar el driver
  (`Oracle.ManagedDataAccess.Core`, fijado por versión y verificado por hash). En una máquina
  sin salida a internet, la variable de entorno `MACSS_ORACLE_DRIVER` apunta a un
  `Oracle.ManagedDataAccess.dll` ya presente.
- No hace falta cliente de Oracle, SQL*Plus ni `tnsnames.ora`.

## Archivos del proyecto

| Archivo | Se versiona | Contenido |
|---|---|---|
| `oraschema.yaml` | sí | Qué esquemas se despliegan y desde qué carpeta. |
| `.env.example` | sí | Contrato del env file. |
| `.env`, `.env.uat`, `.env.production` | **no** | Un env file por ambiente. |
| `<esquema>/**` | sí | Un objeto por archivo: `.sql`, `.pks`, `.pkb`, `.tps`, `.tpb`. Las subcarpetas son libres. |

Claves de `oraschema.yaml`:

| Clave | Obligatoria | Descripción |
|---|---|---|
| `schemas` | sí | Lista de `name` (el esquema) y `path` (la carpeta con sus archivos). El nombre es identidad del proyecto y no puede venir del env file. |
| `lock_timeout` | no | Segundos que un DDL espera por un objeto en uso antes de fallar. Por omisión 30. |
| `drop_objects_not_in_source` | no | Por omisión `true`: lo que está en el servidor y no en el repositorio se borra. Con `false` solo se informa. Equivale a `DropObjectsNotInSource` de sqlpackage. |
| `block_on_data_loss` | no | Por omisión `true`: `-Apply` se detiene si el plan borra una tabla con filas o una columna con valores. Con `false` se aplica y los datos se pierden. Equivale a `BlockOnPossibleDataLoss` de sqlpackage. |

### Qué puede contener un archivo

| Archivo | Sentencias |
|---|---|
| Tabla | `CREATE TABLE`, y opcionalmente sus `CREATE INDEX` y `COMMENT ON`, separadas por `;` |
| Llaves foráneas | `ALTER TABLE ... ADD [CONSTRAINT nombre] FOREIGN KEY ...` |
| Secuencia, vista, sinónimo privado | `CREATE SEQUENCE`, `CREATE OR REPLACE [FORCE] VIEW`, `CREATE OR REPLACE SYNONYM` |
| Código | **Un** objeto PL/SQL por archivo (`PACKAGE`, `PACKAGE BODY`, `PROCEDURE`, `FUNCTION`, `TRIGGER`, `TYPE`, `TYPE BODY`), terminado en una línea con solo `/`. Un trigger puede llevar después su `ALTER TRIGGER ... ENABLE` o `DISABLE`. |

El nombre del esquema en las sentencias es opcional (`"APP"."CLIENTE"` o `cliente`); si se
escribe, debe ser el del esquema que se despliega. Las cláusulas de almacenamiento (tablespace,
`PCTFREE`, `STORAGE`) no se escriben: son frontera del DBA.

Reglas que se comprueban al leer:

- Los archivos son **UTF-8**.
- El código termina en una línea con solo `/`; las sentencias SQL terminan en `;`.
- En una columna van el tipo, `DEFAULT` y `NULL` o `NOT NULL`. Las llaves, los `CHECK` y las
  referencias se escriben como constraint de tabla, con `CONSTRAINT`.
- Una vista escribe sus columnas: `select *` y `alias.*` en la lista principal se rechazan,
  porque Oracle guarda la vista con las columnas ya escritas.
- Un trigger sin `ALTER TRIGGER ... DISABLE` en su archivo se declara **habilitado**.

Un archivo que no cumple una regla, o con una sentencia que el cmdlet no interpreta, detiene la
orden antes de conectarse, con la lista de todos los problemas.

## Contrato del env file

```dotenv
ORAHOST=<servidor>
ORAPORT=1521
ORASERVICE=<servicio>
ORAUSER=<usuario>
ORAPASSWORD=<clave>
```

`ORAPORT` es opcional (1521). `ORASCHEMA` se rechaza: el esquema va en `oraschema.yaml`.
La cuenta debe ser la dueña del esquema, o tener permiso de lectura sobre el diccionario y de
DDL sobre los objetos de ese esquema.

## Qué muestra el plan

```text
  ─── APP ───
  agregar      column       CLIENTE.CORREO
      ALTER TABLE "APP"."CLIENTE" ADD ("CORREO" VARCHAR2(120))
  modificar    column       CLIENTE.NOMBRE  (VARCHAR2(60) -> VARCHAR2(200))
      ALTER TABLE "APP"."CLIENTE" MODIFY ("NOMBRE" VARCHAR2(200))
  reemplazar   package body PKG_CLIENTE  (desde la línea 6: +1 -1)
  borrar       table        TMP_CARGA
      DROP TABLE "APP"."TMP_CARGA"

  Pasos de riesgo (2). No se bloquean: revíselos antes de aplicar.
  PÉRDIDA DE DATOS (1). Impiden aplicar (block_on_data_loss: true):
    tabla TMP_CARGA: tiene filas
  Diferencias que requieren un script manual (1). Impiden aplicar:
```

- **Pasos:** lo que se va a ejecutar, en orden y con su SQL. Del código se muestra dónde
  empieza la diferencia, no el objeto completo.
- **Borrados:** todo lo que está en el servidor y no en el repositorio (objetos, columnas,
  constraints, índices, llaves foráneas, comentarios). Quitar un archivo del repositorio retira
  el objeto. Un índice, un constraint o una llave foránea cuya definición cambió se borra y se
  crea de nuevo.
- **Pasos de riesgo:** todo borrado, cambio de tipo, paso a `NOT NULL`, columna nueva
  `NOT NULL` sin `DEFAULT`, constraint, llave foránea o índice nuevo sobre una tabla que ya
  existe, reemplazo de un tipo. Se aplican; el control es revisar el plan.
- **Pérdida de datos:** una tabla con filas o una columna con valores que el plan borraría. El
  cmdlet lo pregunta al servidor al planificar. Mientras exista, `-Apply` no aplica nada. Se
  resuelve moviendo o borrando antes esos datos, volviendo a declarar el objeto en el
  repositorio, o con `block_on_data_loss: false` si la pérdida es intencional.
- **Diferencias manuales:** una llave primaria o única cuya definición cambió y que otras
  llaves foráneas referencian, o un índice que respalda un constraint y cambió. Se resuelven
  con un script o ajustando el archivo, y mientras existan `-Apply` no aplica nada.
- **En el servidor y no en el repositorio:** aparece solo con
  `drop_objects_not_in_source: false`; lista lo que sobra, sin borrarlo.

## Qué hace -Apply

1. Lee y valida todos los archivos; un problema detiene la orden antes de conectarse.
2. Planifica todos los esquemas y muestra el plan.
3. Se detiene si hay diferencias manuales o pérdida de datos.
4. Pide confirmación (salvo `-AutoApprove`).
5. Comprueba que el esquema no cambió desde que se mostró el plan. Si cambió, recalcula el
   plan y sigue solo si sale idéntico al mostrado.
6. Ejecuta los pasos uno por uno. Primero los borrados, de lo dependiente a lo básico
   (triggers, llaves foráneas, vistas, índices y constraints, código, columnas, tablas).
   Después las creaciones y los cambios, por tipo de objeto: tablas y sus partes, sinónimos,
   especificaciones de paquete, funciones, procedimientos, vistas, cuerpos, triggers e índices
   sobre expresiones. Una vista que depende de otra del mismo plan se reintenta.
7. Recompila lo inválido y verifica.

## Cómo borra

- `DROP` sin `PURGE`, sin `CASCADE CONSTRAINTS` y sin `FORCE`. Si algo más usa el objeto (una
  llave foránea desde otro esquema, por ejemplo), Oracle rechaza el paso y la orden se detiene.
- Una **tabla** borrada va a la papelera de Oracle cuando la base la tiene activa, y se
  recupera con `FLASHBACK TABLE <nombre> TO BEFORE DROP`. Una **columna** borrada no se
  recupera.
- Lo que pertenece a una tabla que se borra (índices, constraints, llaves foráneas) se va con
  ella. El cuerpo de un paquete se va con su especificación.
- Borrar un objeto que otro todavía usa deja al otro inválido: la verificación falla y lo
  nombra.

## Qué verifica

- Ningún objeto que era válido antes quedó inválido. Los que ya estaban inválidos y el plan no
  tocó son la línea base y no cuentan.
- Todo objeto que el plan creó o reemplazó quedó válido, aunque antes estuviera inválido.
- Un plan nuevo sale vacío: la base coincide con el repositorio.

Si algo falla, la orden termina con error y dice qué.

## En un workflow

```yaml
- name: Desplegar la base
  shell: pwsh
  working-directory: code/db
  run: |
    Set-Content .env.production -Value $env:DB_ENV
    Invoke-OraSchema -Apply -EnvFile .env.production -AutoApprove
  env:
    DB_ENV: ${{ secrets.DB_ENV }}
```

El runner necesita llegar al servidor de Oracle. En un PR conviene ejecutar `-Plan` contra el
mismo ambiente y dejar el plan en el registro del job.

## Límites conocidos

- **Sin deshacer.** En Oracle cada DDL confirma solo. Si un paso falla, los anteriores quedan
  aplicados; el error dice cuántos, y repetir la orden retoma desde lo que falta.
- **No renombra.** Un renombrado se ve como un objeto nuevo y uno que sobra: el plan crea el
  nuevo y borra el anterior (y se detiene si el anterior tiene datos). Renombrar se hace con un
  script manual antes de cambiar el archivo.
- **El repositorio debe salir de la base que se despliega.** Contra una base con objetos que
  el repositorio no tiene, el plan los borra. Para una primera comparación use
  `drop_objects_not_in_source: false`.
- **La pérdida de datos se mide en tablas y columnas.** Borrar una secuencia pierde su posición
  y no se bloquea.
- **Columna con índice sobre función:** Oracle rechaza cambiarle el tipo (ORA-30556). Quite el
  índice del repositorio y aplique; luego cambie la columna y vuelva a declarar el índice.
- **Fuera de alcance:** usuarios, roles, permisos, sinónimos públicos, database links, jobs,
  almacenamiento, tablas particionadas, columnas virtuales, vistas materializadas, clases Java.
- **Atributos de tabla:** que una tabla sea temporal o esté organizada por índice se respeta
  al crearla; cambiarlo en una tabla que ya existe no aparece en el plan.
- **Orden por tipo, no por dependencia real.** Si un paso falla porque depende de algo que
  viene después, el error de Oracle lo dice y repetir la orden retoma.
- **Código envuelto** (`wrapped`): se compara y se despliega como texto, pero no se puede
  revisar.
- **Sin candado de despliegue:** dos `-Apply` simultáneos sobre el mismo esquema no están
  protegidos.
- **No usa `DBMS_METADATA_DIFF`**, cuyo uso exige la licencia del Change Management Pack de
  Oracle.
