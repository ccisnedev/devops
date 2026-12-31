# Invoke-PgSchema

Despliega esquemas PostgreSQL de forma declarativa con [pgschema](https://github.com/pgplex/pgschema):
los archivos SQL del repositorio dicen cómo debe quedar la base, y el cmdlet calcula y aplica la
diferencia. Hace lo mismo a mano y en CI; lo único que cambia entre ambientes es el env file.
Las decisiones de diseño están en el ADR 0019.

## Uso

Desde la carpeta de la base (la que contiene `pgschema.yaml`, por ejemplo `code/db`):

```powershell
Invoke-PgSchema -Init                                    # genera los archivos del proyecto
Invoke-PgSchema -Bootstrap -Plan  -EnvFile .env.production   # ensaya init.sql y lo deshace
Invoke-PgSchema -Bootstrap -Apply -EnvFile .env.production   # roles, dueños y esquemas (una vez por ambiente)
Invoke-PgSchema -Plan      -EnvFile .env.production      # qué cambiaría; no modifica nada
Invoke-PgSchema -Apply     -EnvFile .env.production      # aplica, pide confirmación
Invoke-PgSchema -Apply     -EnvFile .env.production -AutoApprove   # sin confirmación (CI)
Invoke-PgSchema -Plan -Schema <esquema>                  # limita a un esquema
```

| Modo | Qué hace | `-AutoApprove` | `-Schema` | `-EnvFile` |
|---|---|---|---|---|
| `-Init` | Copia al directorio actual las plantillas, sin sobrescribir. No toca la red. | no | no | no |
| `-Plan` | Muestra el plan de cada esquema. Es el modo por omisión. | no | sí | sí |
| `-Apply` | Planifica, aplica en el orden declarado y verifica. | sí | sí | sí |
| `-Bootstrap -Plan` | Ensaya `init.sql` con el administrador de la instancia: lo ejecuta, muestra cada sentencia y lo deshace. | no | no | sí |
| `-Bootstrap -Apply` | Ejecuta `init.sql` con el administrador de la instancia. Idempotente. | sí | no | sí |

Los modos son excluyentes; `-Bootstrap` modifica a `-Plan` y a `-Apply`, y solo no hace nada: falla
indicando las dos formas. `-Dump`, `-Script` y la ejecución por WSL ya no existen.

## Requisitos

- **Docker.** pgschema, la base de planificación y el proxy corren en contenedores efímeros
  dentro de una red propia de cada invocación. No hay que instalar pgschema ni PostgreSQL.
- **gcloud**, solo cuando el destino es Cloud SQL. La identidad actual de gcloud necesita
  permiso para suplantar la cuenta de despliegue (`roles/iam.serviceAccountTokenCreator`).
- Módulo `powershell-yaml`.

## Archivos del proyecto

`-Init` genera estas plantillas (con marcadores `<...>` que hay que completar):

| Archivo | Se versiona | Contenido |
|---|---|---|
| `pgschema.yaml` | sí | Nombre de la base, imagen de pgschema fijada por digest, `owner_role`, script `init`, `lock_timeout`, lista ordenada de `schemas` y `init_vars`. |
| `pgschema.toml` | sí | Configuración de pgschema. La plantilla lista todos los esquemas en `[ignore]` para que las claves foráneas entre esquemas se resuelvan al planificar. |
| `init.sql` | sí | Lo que pgschema no gestiona: roles, dueños, esquemas y permisos de esquema. Debe ser idempotente. |
| `.env.example` | sí | Contrato del env file. |
| `.env`, `.env.production` | **no** | Un env file por ambiente. |

Claves de `pgschema.yaml`:

| Clave | Obligatoria | Descripción |
|---|---|---|
| `database` | sí | Nombre de la base. Es identidad del proyecto y no puede venir del env file (ADR 0011). |
| `image` | sí | Imagen de pgschema con digest (`imagen@sha256:<64 hex>`). Una etiqueta se rechaza. |
| `schemas` | sí | Lista de `name` y `file`, en orden de dependencia: un esquema que referencia a otro va después. |
| `plan_image` | no | Imagen del PostgreSQL de planificación. Por omisión `postgres:16`. |
| `plan_seed_schemas` | no | Esquemas que el despliegue no administra pero sus vistas o funciones leen. Su estructura se copia a la base de planificación; quien despliega debe poder leerlos. |
| `proxy_image` | no | Imagen del Cloud SQL Auth Proxy. Por omisión una versión fijada en el módulo. |
| `owner_role` | no | Si se declara, tras aplicar se verifica que ningún objeto tenga otro dueño. |
| `init` | para `-Bootstrap` | Ruta del script de inicialización. |
| `init_vars` | no | Variables de psql para `init.sql` y la clave del env file de donde sale cada una. Las que el ambiente no define no se pasan. |
| `lock_timeout` | no | Se pasa a `pgschema apply --lock-timeout`. |

## Contrato del env file

El env file dice a qué instancia se apunta y con qué usuario. Es uno de dos destinos, nunca ambos.

**PostgreSQL directo (DEV o instancia propia)**

| Clave | Descripción |
|---|---|
| `PGHOST` | Servidor. `localhost`, `127.0.0.1` y `::1` se traducen al anfitrión de Docker. |
| `PGPORT` | Puerto (por omisión 5432). |
| `PGUSER`, `PGPASSWORD` | Usuario de despliegue. |
| `PGSSLMODE` | TLS de la conexión: `disable`, `allow`, `prefer` (por omisión), `require`, `verify-ca` o `verify-full`. `prefer` no verifica el certificado y acepta una conexión sin cifrar: fuera de DEV use al menos `require`. |
| `PGSSLROOTCERT` | Ruta del certificado raíz con el que se verifica el servidor. Obligatorio con `verify-ca` y `verify-full`. El cmdlet lo copia a sus contenedores. |

Por el proxy de Cloud SQL estas dos claves no se usan: el proxy cifra el tramo.

**Cloud SQL**

| Clave | Descripción |
|---|---|
| `CLOUDSQL_INSTANCE` | `<proyecto>:<region>:<instancia>`. Excluyente con `PGHOST`. |
| `DEPLOY_SERVICE_ACCOUNT` | Cuenta que suplanta quien despliega (una persona o CI). |
| `PGUSER` | Usuario IAM de la base (`<cuenta>@<proyecto>.iam`). No hay contraseña. |

**Solo para `-Bootstrap`** (administrador de la instancia, en ambos destinos)

| Clave | Descripción |
|---|---|
| `PGINIT_USER` | Administrador. |
| `PGINIT_PASSWORD` | Su contraseña (DEV). |
| `PGINIT_PASSWORD_SECRET` | Alternativa para la nube: `projects/<proyecto>/secrets/<secreto>/versions/<n>`, leído con la identidad actual de gcloud. |
| `PGINIT_APP_USER`, `PGINIT_APP_PASSWORD` | Valores que `init_vars` puede enviar al script. |

## Cómo se conecta a Cloud SQL

El cmdlet levanta un Cloud SQL Auth Proxy en un contenedor con un token de acceso de la cuenta
de despliegue suplantada, y usa ese mismo token como contraseña del usuario IAM. Al terminar
elimina los contenedores y la red. Todo el flujo es igual para una persona y para CI.

## Qué hace `-Apply`

1. Levanta la sesión (red, base de planificación, proxy si corresponde) y espera a que el destino responda.
2. Toma un candado consultivo: si hay otro despliegue sobre la misma base, falla.
3. Copia a la base de planificación la estructura de los esquemas de `pgschema.yaml` (`schemas`
   y `plan_seed_schemas`), para que las referencias entre esquemas se resuelvan, y las
   extensiones del destino (`pg_trgm`, `citext`), para que se validen los índices y columnas
   que las usan. No lee ningún otro esquema de la base. Una extensión que la imagen de
   planificación no trae no se crea; si hacía falta, el error de pgschema lo dice.
4. Planifica todos los esquemas antes de aplicar el primero y guarda cada plan con la huella
   del esquema. Un esquema que depende de otro que todavía no existe no se puede planificar:
   queda diferido. Pasa con un objeto (una tabla o vista de otro esquema) y con una columna
   que otro esquema agrega en el mismo despliegue.
5. Lista aparte los pasos que pueden perder datos o acceso (`DROP`, `DROP COLUMN`, cambio de
   tipo, `REVOKE`, `TRUNCATE`, `DELETE FROM`). La lista es informativa y no frena nada: el control
   es la revisión del plan real.
6. Si el plan cambia el tipo de una columna que usa una vista, lo dice y se detiene sin aplicar
   nada (vea "Límites conocidos").
7. Pide confirmación (salvo `-AutoApprove`) y aplica esquema por esquema, en el orden declarado,
   el plan guardado: lo aplicado es lo mostrado. Si un esquema cambió en el destino después de
   planificar, pgschema rechaza su plan, a ese esquema no se le aplica nada y hay que repetir la orden.
8. Al llegar a un esquema diferido, lo planifica, muestra su plan y sus pasos de riesgo, y pide
   confirmación de nuevo (salvo `-AutoApprove`). Si se rechaza, termina y dice qué quedó aplicado.

## Qué hace `-Bootstrap`

`init.sql` lo ejecuta `psql`, no pgschema, así que no hay una diferencia calculada que mostrar.
El cmdlet lo corre en **una sola transacción**:

- `-Bootstrap -Plan` es un ensayo real: ejecuta el script, muestra cada sentencia con su resultado
  y termina con `ROLLBACK`. Si una sentencia falla, falla igual que fallaría el `-Apply`. Termina
  con `Ensayo terminado: no se aplicó ningún cambio.`
- `-Bootstrap -Apply` pide confirmación (salvo `-AutoApprove`), toma el candado de despliegue y
  termina con `COMMIT`. Si algo falla, no queda nada aplicado.

Las variables de `init_vars` llegan al script como variables de psql, igual que antes, pero sus
valores viajan por el entorno del proceso y se leen con `\getenv` (psql 15 o superior en
`plan_image`): ninguna contraseña aparece en la línea de órdenes. En la salida, los valores de las
variables cuyo nombre o clave del env file indica un secreto (`password`, `secret`, `token`, `key`,
`clave`) se muestran como `***`.

Lo que el script no puede traer, y el cmdlet rechaza antes de conectar:

- control de transacciones propio (`BEGIN`, `COMMIT`, `ROLLBACK`, `START TRANSACTION`): un `COMMIT`
  confirmaría el ensayo. El `BEGIN ... END` de un bloque `DO` no cuenta;
- `\connect`, que saldría de la transacción.

Tampoco puede tener sentencias que PostgreSQL no ejecuta dentro de una transacción (`CREATE DATABASE`,
`VACUUM`, `CREATE INDEX CONCURRENTLY`, `ALTER SYSTEM`): fallan, también dentro de un `\gexec`.

Un `ROLLBACK` no deshace el avance de las secuencias. Un script de roles y permisos no las usa.

## Qué verifica después de aplicar

- Un plan nuevo de cada esquema aplicado debe salir vacío.
- No debe haber índices inválidos (por ejemplo un `CREATE INDEX CONCURRENTLY` que falló a medias).
- Si hay `owner_role`, ningún objeto de los esquemas aplicados tiene otro dueño.

Si algo falla, el cmdlet termina con error y nombra el problema.

## En un workflow

```yaml
- name: db
  shell: pwsh
  working-directory: code/db
  run: |
    Import-Module macss-devops -Force
    Invoke-PgSchema -Apply -EnvFile .env.production -AutoApprove
```

El env file llega como secreto del environment (ADR 0015): el job lo escribe en
`code/db/.env.production` antes de este paso. No se indica cuenta de servicio en la
autenticación del job: el cmdlet suplanta `DEPLOY_SERVICE_ACCOUNT`, igual que una persona.

## Límites conocidos

- El token de Cloud SQL dura una hora: es el techo de duración de un despliegue.
- Cada esquema se aplica en una transacción, pero el conjunto no. Si falla el segundo, el
  primero ya quedó aplicado; el mensaje de error dice cuáles. Se corrige y se repite `-Apply`.
- El candado es consultivo: protege contra otro `Invoke-PgSchema`, no contra otras herramientas.
- Un renombrado aparece en el plan como `DROP` más `ADD`, porque así lo ejecuta pgschema.
- pgschema no gestiona roles ni permisos de esquema: eso es `-Bootstrap`.
- La lista de pasos de riesgo no evalúa sentencias dentro de cuerpos de función entre `$$`
  o `$nombre$`: son código que se guarda, no pasos del plan.
- pgschema no puede cambiar el tipo de una columna que usa una vista o una regla. PostgreSQL
  rechaza el `ALTER COLUMN ... TYPE` (SQLSTATE 0A000) y pgschema no borra ni recrea las vistas.

### Cambio de tipo en una columna usada por una vista

`-Plan` lo avisa con la columna y las vistas que la usan, también las de otros esquemas, y
`-Apply` se detiene antes de tocar el primer esquema. Una vista que el mismo plan borra antes del
cambio no cuenta. El cambio se hace con un script aparte, que corre el DBA en una sola transacción:

1. Guardar de cada vista dependiente la definición (`pg_get_viewdef`), el dueño, las opciones
   (`reloptions`), el comentario y los permisos. Incluir las vistas que dependen de esas vistas.
2. Borrar las vistas, de la más dependiente a la menos.
3. Cambiar los tipos con `ALTER TABLE ... ALTER COLUMN ... TYPE`.
4. Recrear las vistas en orden inverso y restituir dueño, opciones, comentario y permisos.
5. Comprobar dentro de la transacción que las vistas y sus permisos son los de antes; si no, `ROLLBACK`.

Después, `Invoke-PgSchema -Plan` debe salir sin ese cambio.
