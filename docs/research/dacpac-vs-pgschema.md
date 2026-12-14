# De dacpac a pgschema: despliegue declarativo de esquemas en SQL Server y PostgreSQL

> **Estado:** borrador. Comparado contra `macss-devops` 9.0.2. El comportamiento de `Invoke-PgSchema`
> se comprobó el 2026-12-14 contra PostgreSQL 16 en contenedores, con la imagen de pgschema que fija
> la plantilla. Cada afirmación sobre pgschema y SqlPackage tiene su evidencia (una prueba propia o
> una cita textual de la documentación oficial) en el [anexo](#anexo-evidencia).

## Para quién es esto

Para quien despliega bases SQL Server con un SQL Project (`.sqlproj`) y `sqlpackage`, y ahora tiene
que hacer lo mismo en PostgreSQL. En SQL Server el modelo declarativo viene de fábrica: describes
el estado deseado, la herramienta calcula la diferencia y genera el script. En PostgreSQL no hay un
equivalente oficial, y la mayoría de las guías te lleva a migraciones versionadas (Flyway,
Liquibase, `golang-migrate`), que es otro modelo mental.

[pgschema](https://www.pgschema.com) es lo más parecido a dacpac que he encontrado para PostgreSQL.
Este documento compara los dos a partir de dos cmdlets reales de `macss-devops`:
[`Invoke-SqlPackage`](../../code/powershell/Functions/Invoke-SqlPackage.ps1) e
[`Invoke-PgSchema`](../../code/powershell/Functions/Invoke-PgSchema.ps1). Los dos exponen la
misma taxonomía `-Init` / `-Plan` / `-Apply`
([ADR 0002](../adr/0002-publish-lifecycle-taxonomy.md)).

## El mismo modelo mental

Los dos son **declarativos**: el repositorio contiene el estado deseado del esquema, no la
secuencia de cambios para llegar a él.

```
estado deseado (repo)  ──┐
                         ├──► diff ──► plan (revisable) ──► apply
estado actual (servidor) ┘
```

| Etapa | SQL Server (`sqlpackage`) | PostgreSQL (`pgschema`) |
|---|---|---|
| Estado deseado | `.sqlproj` + archivos `.sql`, compilados a `.dacpac` | Archivos `.sql` planos (`main.sql`, con `\i` para dividir) |
| Validación del estado deseado | `dotnet build`: compila el modelo y resuelve referencias | `plan` aplica el SQL deseado en un PostgreSQL de planificación y lo inspecciona |
| Plan | `DeployReport` (XML) | `plan`: salida legible, JSON o SQL |
| Script exacto | `/Action:Script` | `plan --output-sql` |
| Aplicar | `/Action:Publish` | `apply`, con un plan guardado (`--plan`) o recalculándolo (`--file`) |
| Capturar el estado actual | `/Action:Extract` → `.dacpac` | `dump` → SQL |

## Equivalencia en `macss-devops`

| `Invoke-SqlPackage` | `Invoke-PgSchema` | Notas |
|---|---|---|
| `-Init` → `sqlpackage.yaml` + `.env` | `-Init` → `pgschema.yaml`, `pgschema.toml`, `init.sql`, `.env.example` | Configuración versionada, credenciales fuera del repositorio |
| `-Plan` → `DeployReport` | `-Plan` → plan legible de cada esquema y lista de pasos de riesgo | |
| `-Apply` = build → plan → confirmar → publish | `-Apply` = plan de todos los esquemas → confirmar → aplicar **el plan mostrado** → verificar | [ADR 0009](../adr/0009-deploy-plan-artifact-and-apply-parity.md): lo aplicado es lo planificado |
| `-Script` | — | El plan legible de pgschema ya incluye el DDL completo |
| `-Extract` | — | `pgschema dump` existe, pero el cmdlet no lo expone |
| `-Export` / `-Import` (`.bacpac`) | — | pgschema no maneja datos: `pg_dump` / `pg_restore` |
| — (logins y usuarios son del DBA) | `-Bootstrap -Plan` / `-Bootstrap -Apply` | Roles, dueños y esquemas con `init.sql`; ver [§9](#9-lo-que-la-herramienta-no-gestiona-inicialización) |
| Identidad: `<Name>` del `.sqlproj` | Identidad: `database:` de `pgschema.yaml` | [ADR 0011](../adr/0011-db-identity-from-project-file.md) |
| Destino: `-EnvFile` con `DB_SERVER`, `DB_USER`, `DB_PASSWORD` | Destino: `-EnvFile` con `PGHOST`, `PGUSER`, `PGPASSWORD`, `PGSSLMODE`, o `CLOUDSQL_INSTANCE` con IAM | Variables estándar de libpq |
| Secretos en el modelo: `SQLVAR_*` → `/v:` (SQLCMD) | `init_vars` solo para `init.sql` (variables de psql) | pgschema no sustituye variables en el esquema |
| `sqlpackage` nativo | pgschema, la base de planificación y el proxy de Cloud SQL en contenedores Docker efímeros | [ADR 0019](../adr/0019-invoke-pgschema-en-contenedores.md) |

## Diferencias que importan

### 1. Unidad de despliegue: la base contra el esquema

Un dacpac describe **una base completa**. pgschema trabaja **un esquema a la vez** (`--schema`).
Por eso `pgschema.yaml` declara una lista ordenada de esquemas, cada uno con su archivo, y el
cmdlet los recorre.

No hay un plan único para toda la base, y eso tiene tres consecuencias que el cmdlet tuvo que
resolver:

- **Referencias entre esquemas.** Una vista de `ventas` que lee `auth.usuarios` no se puede validar
  si la base de planificación no tiene `auth`. El cmdlet copia a esa base la estructura de los
  esquemas del despliegue (sin datos, dueños ni permisos) antes de planificar. Solo lee esos
  esquemas: el usuario de despliegue no necesita permisos sobre el resto de la base.
- **Orden.** Si `ventas` usa una tabla o una columna que `auth` agrega en el mismo despliegue,
  `ventas` no se puede planificar todavía. Queda **diferido**: se planifica, se muestra y se
  confirma aparte después de aplicar `auth`.
- **Atomicidad.** Cada esquema se aplica por separado. Si falla el segundo, el primero ya quedó
  aplicado. Para reducir ese riesgo, el cmdlet planifica todos los esquemas antes de aplicar el
  primero.

En SQL Server nada de esto existe: el modelo compilado resuelve todas las referencias de la base,
y `sqlpackage` ordena las dependencias solo.

### 2. Frontera con el DBA: casi incluida en el diseño

En SQL Server, `macss-devops` tuvo que **defenderse** del alcance de `sqlpackage`:

- **[ADR 0013](../adr/0013-deploy-does-not-manage-instance-accounts.md).** Con
  `DropObjectsNotInSource: true`, un despliegue que solo agregaba tres columnas iba a borrar
  7 usuarios de producción, 12 membresías de rol y 8 permisos. Se corrigió con
  `DoNotDropObjectTypes: "Logins;Users"`, `DropPermissionsNotInSource: false` y
  `DropRoleMembersNotInSource: false`.
- **[ADR 0016](../adr/0016-deploy-does-not-manage-instance-options.md).** `ScriptDatabaseOptions`
  (activo por omisión) devolvió a `FULL` el modelo de recuperación que el DBA había puesto en
  `SIMPLE`, con `WITH ROLLBACK IMMEDIATE`, y el `DeployReport` **no lo mostraba**. Solo aparecía en
  el `.sql` de `-Script`.

pgschema **no gestiona** roles, usuarios, bases, tablespaces, extensiones ni opciones de base
([unsupported](https://www.pgschema.com/syntax/unsupported), [FAQ](https://www.pgschema.com/faq)).
Gran parte de la frontera que en SQL Server costó dos ADR aquí viene de serie.

Hay dos matices, los dos comprobados:

- **Los permisos sobre objetos sí, y en modo declarativo.** Si una tabla tiene un `GRANT` que el
  archivo no declara, el plan lo **revoca**:

  ```
  Privileges:
    - escritor
  REVOKE INSERT, UPDATE ON TABLE t FROM escritor;
  ```

  Es el equivalente de `DropPermissionsNotInSource: true`, justo lo que el ADR 0013 tuvo que
  apagar en SQL Server. En pgschema no se apaga: los permisos sobre tablas, vistas y funciones
  se declaran en el repositorio o se pierden en el siguiente despliegue. `Invoke-PgSchema` pone
  cada `REVOKE` en la lista de pasos de riesgo para que no pase inadvertido.
- **Los dueños no.** Una tabla que pertenece a otro rol no genera cambios en el plan. Los
  objetos nuevos quedan a nombre del rol que ejecuta `apply`. Por eso conviene desplegar siempre
  con el mismo rol, y `owner_role` en `pgschema.yaml` hace que el cmdlet verifique después de
  aplicar que ningún objeto tenga otro dueño.

### 3. Pérdida de datos

| | SQL Server | PostgreSQL |
|---|---|---|
| Bloqueo nativo | `BlockOnPossibleDataLoss: true` aborta el publish | No hay. El plan muestra los `DROP` como cualquier otro paso |
| En `macss-devops` | La plantilla lo deja activo | Lista aparte de pasos de riesgo: `DROP`, `DROP COLUMN`, `DROP CONSTRAINT`, cambio de tipo, `REVOKE`, `TRUNCATE`, `DELETE FROM` |

Si vienes de dacpac, esta es la diferencia más peligrosa: **pgschema no te va a frenar**.

`Invoke-PgSchema` decidió no poner un freno automático
([ADR 0019 §5](../adr/0019-invoke-pgschema-en-contenedores.md)). Un freno produce falsos
positivos, se acaba desactivando, y la decisión de si un `DROP` es correcto la debe tomar quien
conoce los datos. En su lugar, la lista de riesgo pone delante lo que no debe pasar inadvertido,
y el control es la revisión del plan real, que además está garantizado ([§5](#5-el-plan-como-contrato)).

Hay un caso en el que el cmdlet sí se detiene: **un cambio de tipo en una columna que usa una
vista**. PostgreSQL lo rechaza (SQLSTATE 0A000) y pgschema no borra ni recrea las vistas, así que
`-Apply` fallaría a mitad. El cmdlet lo detecta al planificar, nombra la columna y las vistas, y no
aplica nada. En SQL Server el mismo cambio no requiere intervención: `sqlpackage` refresca la vista
con `sp_refreshsqlmodule` después del `ALTER COLUMN`, y si la vista tiene `SCHEMABINDING`, se lo
quita antes y se lo repone después.

### 4. Renombres

| SQL Server | PostgreSQL |
|---|---|
| `refactorlog`: el diseñador de SSDT registra el renombre y `sqlpackage` emite `sp_rename` | No hay detección: un renombre aparece como **DROP + ADD** ([data-migration](https://www.pgschema.com/workflow/data-migration)) |

En pgschema, renombrar una columna en el archivo produce `DROP COLUMN` seguido de `ADD COLUMN`:

- Si la columna nueva admite nulos, el apply funciona y **los datos se pierden**: la columna
  renombrada queda vacía.
- Si es `NOT NULL` y la tabla tiene filas, el apply falla (SQLSTATE 23502) y el grupo transaccional
  se revierte. No se pierde nada, pero el despliegue tampoco avanza.

La lista de riesgo lo marca como `DROP COLUMN`, pero no sabe que era un renombre. En SQL Server,
con el refactorlog, el mismo cambio genera `EXECUTE sp_rename` y los datos se conservan. Un renombre se
hace fuera de la herramienta (un `ALTER TABLE ... RENAME COLUMN` previo), y después el archivo se
actualiza para que el plan salga vacío.

### 5. El plan como contrato

| | `DeployReport` | Plan de pgschema |
|---|---|---|
| ¿Garantiza que la base no cambió entre el plan y el apply? | No: `Publish` recalcula la diferencia | Sí: el plan guarda una huella del esquema y `apply --plan` falla con *schema fingerprint mismatch* si cambió |
| ¿Muestra todo lo que se ejecutará? | No siempre (incidente del ADR 0016) | Sí: el DDL completo está en el plan |
| ¿Atado a la versión de la herramienta? | No | Sí: un plan se aplica con la misma versión de pgschema que lo generó |

Aquí pgschema **supera** a dacpac, y `Invoke-PgSchema` lo aprovecha: guarda el plan de cada esquema
con su huella y aplica ese archivo, no un plan recalculado. Lo comprobé simulando a otra
herramienta que agrega una columna con datos mientras el operador confirma:

```
─── aplicando c ───
Error: schema fingerprint mismatch - expected: b72cab7389411720, actual: 2396e3acf1396f95
ERROR: El esquema 'c' cambió en 'localhost:55499' después de mostrarse su plan: no se le aplicó nada.
```

Si `apply` hubiera recalculado el plan, la columna nueva no habría estado en el archivo y el
recálculo la habría borrado con sus datos. Con la huella, no se aplica nada y la columna se
conserva.

La imagen de pgschema se fija por digest en `pgschema.yaml`, así que el plan y el apply usan
siempre la misma versión.

### 6. Transacciones y DDL en línea

- `sqlpackage` no envuelve el despliegue en una transacción: `IncludeTransactionalScripts` viene en
  `False`. Con el valor por omisión, el script generado no tiene ningún `BEGIN TRANSACTION`. Con
  `True`, agrega `SET XACT_ABORT ON`, `BEGIN TRANSACTION` y un `COMMIT` o `ROLLBACK` final según
  haya habido errores. La plantilla de `macss-devops` no la activa.
- pgschema aplica por **grupos transaccionales** y ejecuta fuera de transacción lo que PostgreSQL
  no permite dentro, como `CREATE INDEX CONCURRENTLY`. Un apply puede quedar **parcialmente
  aplicado** si falla un paso no transaccional ([apply](https://www.pgschema.com/cli/apply)).
  `Invoke-PgSchema` busca después índices inválidos, que son el rastro típico de un
  `CONCURRENTLY` fallido.
- pgschema genera DDL en línea por defecto: índices con `CONCURRENTLY`, y constraints con
  `NOT VALID` seguido de `VALIDATE` ([online-ddl](https://www.pgschema.com/workflow/online-ddl)).
  `--lock-timeout` reintenta con backoff. `Invoke-PgSchema` lo expone como `lock_timeout` en
  `pgschema.yaml`.
- Dos despliegues a la vez sobre la misma base son un riesgo en los dos mundos. `Invoke-PgSchema`
  toma un candado consultivo (`pg_advisory_lock`) durante todo `-Apply`. Protege contra otro
  `Invoke-PgSchema`, no contra otras herramientas.

### 7. Datos

| SQL Server | PostgreSQL |
|---|---|
| Post-deploy scripts para datos de referencia; `.bacpac` para esquema + datos | "pgschema manages schema state, not data". Sin seed ni export/import |

Los datos de referencia van en un paso aparte del pipeline. Para respaldo y restauración,
`pg_dump` / `pg_restore`.

### 8. Plataforma

`sqlpackage` corre en Windows, Linux y macOS. pgschema publica binarios solo para Linux y macOS, y
recomienda WSL o una VM en Windows ([installation](https://www.pgschema.com/installation)).

La primera versión de `Invoke-PgSchema` ejecutaba pgschema dentro de WSL. La actual lo ejecuta en
contenedores Docker, con la imagen fijada por digest, junto con la base de planificación y, en la
nube, el Cloud SQL Auth Proxy. Cada invocación crea su propia red y la elimina al terminar, también
si falla. No hay que instalar pgschema ni PostgreSQL, y el mismo flujo corre en Windows, Linux y CI.

Que pgschema no tenga binario para Windows deja de importar: lo que se necesita en la máquina es
Docker.

### 9. Lo que la herramienta no gestiona: inicialización

En SQL Server, logins, usuarios y opciones de la instancia son del DBA, y el despliegue se limita a
no tocarlos (ADR 0013 y 0016). En PostgreSQL alguien tiene que crear los roles, los esquemas y sus
dueños antes del primer `apply`, y pgschema no lo hace.

`Invoke-PgSchema` lo separa en `init.sql`, que ejecuta `psql` con el administrador de la instancia:

- `-Bootstrap -Plan` es un **ensayo real**: corre el script dentro de una transacción, muestra cada
  sentencia con su resultado y termina con `ROLLBACK`. El DBA ve qué haría el script sin dejar
  nada creado.
- `-Bootstrap -Apply` pide confirmación, toma el candado y termina con `COMMIT`. Si algo falla, no
  queda nada aplicado.
- Las contraseñas que necesita el script (`init_vars`) viajan por el entorno del proceso y se leen
  con `\getenv`. No aparecen en la línea de órdenes, y en la salida se muestran como `***`.

En SQL Server no hay un equivalente directo. Ese trabajo vive en scripts del DBA, fuera de
`sqlpackage`.

## Estado de la implementación

`Invoke-SqlPackage` llegó a su forma actual por incidentes de producción (ADR 0009, 0011, 0013 y
0016). `Invoke-PgSchema` alcanzó esa paridad en la versión 9.0.2:

- [x] `-Apply` muestra el plan antes de confirmar y aplica el plan mostrado (ADR 0009).
- [x] Confirmación con `Confirm-MacssChange` y `-AutoApprove`, no desde un archivo versionado (ADR 0002).
- [x] `-EnvFile` elige el destino; `database` sale del proyecto (ADR 0011).
- [x] Pasos de riesgo visibles en el plan, sin freno automático (ADR 0019 §5).
- [x] Verificación posterior: plan vacío, sin índices inválidos y dueños correctos.
- [x] Suites de Pester y pruebas contra PostgreSQL en contenedor.

Lo que sigue abierto son límites de pgschema, no del cmdlet: renombres, cambios de tipo con vistas
dependientes y la falta de atomicidad entre esquemas. Están en "Límites conocidos" del
[README del cmdlet](../../code/powershell/Resources/Invoke-PgSchema/README.md).

## Conclusión

pgschema no es un dacpac para PostgreSQL. Comparte el modelo declarativo, pero difiere en
alcance (esquema contra base), en seguridad (sin bloqueo de pérdida de datos ni renombres, pero con
un plan respaldado por una huella) y en filosofía (no toca cuentas ni opciones de la instancia).

Para quien viene de SQL Server, el resumen es:

- **Lo que ganas:** el plan revisado es el plan aplicado, DDL en línea por defecto y una frontera
  con el DBA que casi no tienes que configurar.
- **Lo que pierdes:** `BlockOnPossibleDataLoss`, refactorlog, variables SQLCMD en el esquema,
  `.bacpac` y el manejo automático de las vistas que dependen de una columna.
- **Lo que tienes que poner tú:** la revisión de los pasos de riesgo, el cuidado con los renombres,
  los `GRANT` declarados en el repositorio y un paso de inicialización para roles y esquemas.

## Referencias

- pgschema: [plan](https://www.pgschema.com/cli/plan), [plan-db](https://www.pgschema.com/cli/plan-db),
  [apply](https://www.pgschema.com/cli/apply), [dump](https://www.pgschema.com/cli/dump),
  [ignore](https://www.pgschema.com/cli/ignore), [unsupported](https://www.pgschema.com/syntax/unsupported),
  [online DDL](https://www.pgschema.com/workflow/online-ddl),
  [data migration](https://www.pgschema.com/workflow/data-migration), [FAQ](https://www.pgschema.com/faq),
  [installation](https://www.pgschema.com/installation)
- SqlPackage: [documentación](https://learn.microsoft.com/sql/tools/sqlpackage),
  [propiedades de Publish](https://learn.microsoft.com/sql/tools/sqlpackage/sqlpackage-publish)
- `macss-devops`: [ADR 0002](../adr/0002-publish-lifecycle-taxonomy.md),
  [0009](../adr/0009-deploy-plan-artifact-and-apply-parity.md),
  [0011](../adr/0011-db-identity-from-project-file.md),
  [0013](../adr/0013-deploy-does-not-manage-instance-accounts.md),
  [0016](../adr/0016-deploy-does-not-manage-instance-options.md),
  [0019](../adr/0019-invoke-pgschema-en-contenedores.md);
  [README de `Invoke-PgSchema`](../../code/powershell/Resources/Invoke-PgSchema/README.md)

## Anexo: evidencia

Pruebas del 2026-12-14 en contenedores: `postgres:16`, pgschema 2.0.0 (la imagen fijada por digest
en la plantilla), `mcr.microsoft.com/mssql/server:2022-latest` y `sqlpackage` 170.0.94.3. Las citas
de documentación son textuales y se consultaron el mismo día.

### SqlPackage

| Afirmación | Evidencia |
|---|---|
| `IncludeTransactionalScripts` viene en `False` | Ayuda de `sqlpackage /Action:Publish /?`: `/p:IncludeTransactionalScripts=(BOOLEAN 'False')`, "Specifies whether transactional statements should be used where possible when you publish to a database." La [página de Publish](https://learn.microsoft.com/sql/tools/sqlpackage/sqlpackage-publish) dice lo mismo. La plantilla de `macss-devops` no la modifica. |
| Sin la propiedad no hay transacción; con ella, sí | `/Action:Script` sobre el mismo `.dacpac` y la misma base. Por omisión, ninguna línea con `TRANSACTION`. Con `/p:IncludeTransactionalScripts=True`: `SET XACT_ABORT ON`, `BEGIN TRANSACTION`, `IF EXISTS (SELECT * FROM #tmpErrors) ROLLBACK TRANSACTION` y `COMMIT TRANSACTION`. |
| `BlockOnPossibleDataLoss` en `True`, `DropPermissionsNotInSource` y `DropObjectsNotInSource` en `False`, `ScriptDatabaseOptions` en `True` | Ayuda de `sqlpackage` 170 y [página de Publish](https://learn.microsoft.com/sql/tools/sqlpackage/sqlpackage-publish): `BlockOnPossibleDataLoss=(BOOLEAN 'True')`, `DropPermissionsNotInSource=(BOOLEAN 'False')`, `DropObjectsNotInSource=(BOOLEAN 'False')`, `ScriptDatabaseOptions=(BOOLEAN 'True')`. |
| `sqlpackage` resuelve las vistas que dependen de un cambio de tipo | `datetime` → `datetime2(3)` en una columna usada por una vista. Vista normal: `ALTER COLUMN` y después `EXECUTE sp_refreshsqlmodule N'[dbo].[v]'`. El publish real terminó con "Successfully published database." y conservó la fila. Vista con `SCHEMABINDING`: "Removing schema binding from [dbo].[vb]", `ALTER COLUMN` y "Adding schema binding to [dbo].[vb]". |
| El refactorlog convierte un renombre en `sp_rename` | Proyecto `Microsoft.Build.Sql` 1.0.0 con un refactorlog `nombre` → `nombre_completo`. El script generó `EXECUTE sp_rename @objname = N'[dbo].[cliente].[nombre]', @newname = N'nombre_completo', @objtype = N'COLUMN'` y registró la operación en `[dbo].[__RefactorLog]`. Después del publish, la fila conservó `Ana`. Documentación: "the dynamically generated deployment plan uses the refactor log to interpret changes as renames or moves instead of drop-and-create operations" ([refactor overview](https://learn.microsoft.com/sql/tools/sql-database-projects/concepts/refactor-overview)). |
| `DeployReport` es XML | El archivo generado empieza con `<DeploymentReport xmlns="http://schemas.microsoft.com/sqlserver/dac/DeployReport/2012/02">`. Documentación: "The SqlPackage DeployReport action creates an XML report of the changes that would be made by a publish action." ([DeployReport](https://learn.microsoft.com/sql/tools/sqlpackage/sqlpackage-deploy-drift-report)). |
| `Publish` recalcula la diferencia | Entre los parámetros de `/Action:Publish` no hay ninguno que reciba un plan o un reporte previo: solo origen (`SourceFile`, `Source*`), destino (`Target*`) y salidas (`DeployReportPath`, `DeployScriptPath`). |
| Corre en Windows, Linux y macOS | "SqlPackage runs on Windows, macOS, and Linux, and is available to install through `dotnet tool` or as a standalone zip download." ([descarga](https://learn.microsoft.com/sql/tools/sqlpackage/sqlpackage-download)). |
| Incidentes de producción de §2 | [ADR 0013](../adr/0013-deploy-does-not-manage-instance-accounts.md) (el `DeployReport` con 7 usuarios, 12 membresías y 8 permisos por borrar) y [ADR 0016](../adr/0016-deploy-does-not-manage-instance-options.md) (`SET RECOVERY FULL WITH ROLLBACK IMMEDIATE` ausente del `DeployReport`). |

### pgschema

| Afirmación | Evidencia |
|---|---|
| Renombrar es `DROP` + `ADD` | Archivo con `nombre` renombrada a `nombre_completo`. El plan muestra `- nombre (column)` y `+ nombre_completo (column)`, con `ALTER TABLE cliente DROP COLUMN nombre;` y `ALTER TABLE cliente ADD COLUMN nombre_completo text NOT NULL;`. Documentación: "`RENAME` is not supported." ([unsupported](https://www.pgschema.com/syntax/unsupported)). |
| Con `NOT NULL` falla y se revierte; sin `NOT NULL` pierde los datos | `NOT NULL`: "ERROR: column "nombre_completo" of relation "cliente" contains null values (SQLSTATE 23502)" y la tabla sigue con `id,nombre`. Nullable: "Changes applied successfully!" y la fila queda `1 \| (vacío)`; `Ana` se perdió. |
| DDL en línea sin activar nada | El mismo plan, sin opciones extra: `FOREIGN KEY ... NOT VALID` y `VALIDATE CONSTRAINT` en grupos separados, `CHECK ... NOT VALID` y `VALIDATE`, y `CREATE INDEX CONCURRENTLY IF NOT EXISTS`, seguido de un grupo `-- pgschema:wait` que espera a que el índice sea válido. |
| Grupos transaccionales y aplicación parcial | El plan numera los grupos (`-- Transaction Group #1` … `#6`). Documentación: "Changes run in transaction groups with automatic rollback of the failing group" ([apply](https://www.pgschema.com/cli/apply)); "When migrations include non-transactional DDL statements, partial application may occur if a later statement fails" ([FAQ](https://www.pgschema.com/faq)). |
| El plan guarda una huella y la versión | El JSON del plan tiene `pgschema_version`, `source_fingerprint` (con `hash`) y `groups`. El rechazo por huella se probó con `Invoke-PgSchema` (§5). Documentación: "pgschema version: Must match the version used to generate the plan" ([apply](https://www.pgschema.com/cli/apply)). |
| `--lock-timeout` reintenta | "When set, a failed attempt to acquire a lock is automatically retried with exponential backoff instead of failing immediately. `CREATE INDEX CONCURRENTLY` is never retried." ([apply](https://www.pgschema.com/cli/apply)). |
| Salida legible, JSON o SQL | `--output-human`, `--output-json` y `--output-sql` ([plan](https://www.pgschema.com/cli/plan)); "This JSON format is the same format accepted by the apply command". |
| No gestiona roles, bases, tablespaces, extensiones ni opciones | "pgschema focuses on schema structure (tables, indexes, functions, etc.) and doesn't manage: Database-level settings, User/role management, Tablespace configuration, Extensions" ([FAQ](https://www.pgschema.com/faq)). |
| No gestiona datos | "pgschema manages schema state, not data." ([data migration](https://www.pgschema.com/workflow/data-migration)). |
| Sin binario para Windows | "Windows is not supported. Please use WSL (Windows Subsystem for Linux) or a Linux VM." ([installation](https://www.pgschema.com/installation)). La release v2.0.1 publica binarios `linux-amd64`, `linux-arm64`, `darwin-amd64` y `darwin-arm64`, más `.deb` y `.rpm`. |
| Revoca los `GRANT` no declarados e ignora a los dueños | Prueba propia con `Invoke-PgSchema` 9.0.2 (§2): un `GRANT INSERT, UPDATE` no declarado produjo `REVOKE INSERT, UPDATE ON TABLE t FROM escritor;`, y una tabla de otro dueño no generó cambios. |

### `Invoke-PgSchema`

Lo que §1, §5, §6 y §9 dicen del cmdlet se probó contra la 9.0.2 descargada de PSGallery (ver el
registro de las issues #118 a #125 y #132 a #134). En el código:

- Pasos de riesgo: `Get-PgSchemaRiskyStep` en
  [`PgSchemaHelpers.ps1`](../../code/powershell/Private/PgSchemaHelpers.ps1) (`DROP`,
  `DROP COLUMN`, `DROP CONSTRAINT`, `ALTER COLUMN ... TYPE`, `REVOKE`, `TRUNCATE`, `DELETE FROM`).
- Candado: `pg_try_advisory_lock(hashtext(...))`, sostenido por un `psql` durante todo `-Apply`.
- Verificación posterior: índices con `not i.indisvalid` en los esquemas del despliegue y dueños
  distintos de `owner_role`.
