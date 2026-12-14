# ADR 0019: Invoke-PgSchema 2, todo en contenedores con imagen fijada por digest

**Estado:** Propuesto (2026-12-10)

**Relacionada con:** ADR 0002 (taxonomía Init/Plan/Apply), ADR 0011 (la identidad de la base
vive en el proyecto), ADR 0012 (una deprecación falla o se borra), ADR 0015 (el env file llega a
CI como secreto del environment), ADR 0020 (Publish-CloudRun).

## Contexto

`Invoke-PgSchema` 1.x dependía de herramientas instaladas en la máquina de quien despliega
(pgschema, un PostgreSQL de planificación, `psql`) y tenía caminos auxiliares: `-Dump`, `-Script`
y la ejecución por WSL. El destino previsto ahora es Cloud SQL, donde no hay contraseña: se
entra con autenticación IAM como la cuenta de despliegue. Una persona y un job de CI deben hacer
exactamente lo mismo, con el mismo comando y distinto env file.

## Decisión

### 1. Todo corre en contenedores, con la imagen de pgschema fijada por digest

pgschema, la base de planificación (PostgreSQL efímero, que también es el cliente `psql`) y, si el
destino es Cloud SQL, el Cloud SQL Auth Proxy corren en contenedores dentro de una red propia de
cada invocación. Los requisitos pasan a ser Docker y, para Cloud SQL, gcloud.

`pgschema.yaml` debe declarar `image` con `@sha256:<64 hex>`; una etiqueta se rechaza al leer la
configuración, porque puede cambiar de contenido sin aviso y el plan dejaría de ser reproducible.

Los archivos entran a los contenedores con `docker cp`, no con montajes: así funciona igual con
Docker Desktop y en un runner que usa el Docker de su servidor, donde las rutas del runner no
existen para los contenedores. Antes de copiar se excluyen los env files y `.git`.

### 2. Proxy de Cloud SQL con token de la cuenta suplantada y autenticación IAM manual

El cmdlet obtiene un token de acceso de `DEPLOY_SERVICE_ACCOUNT` por suplantación y lo entrega al
proxy (`CSQL_PROXY_TOKEN`). El mismo token se usa como contraseña del usuario IAM de la base. El
proxy solo transporta.

No se usa `--auto-iam-authn`: con un token fijo el proxy no conoce su vencimiento, da por vencido
su certificado y lo renueva en cada conexión hasta agotar la cuota de la API. Con la
autenticación IAM manual el certificado se obtiene una vez. El resultado es que una persona (con
permiso para suplantar la cuenta) y un job de CI usan la misma identidad y no hay secretos de
base de datos que custodiar.

### 3. Un despliegue a la vez, con un candado consultivo sostenido por una sesión ociosa

`-Apply` toma `pg_try_advisory_lock` sobre una clave fija desde un `psql` en segundo plano en el
contenedor de planificación. El candado vive mientras viva esa sesión y se suelta solo si el
cmdlet muere. La sesión no duerme en un `pg_sleep` largo: repite una consulta corta cada 5
segundos para que el servidor note de inmediato que el cliente desapareció. Si otro despliegue
tiene el candado, el cmdlet falla con un mensaje que lo dice.

### 4. Plan diferido cuando un esquema referencia a otro aún no aplicado

Se planifican todos los esquemas antes de aplicar el primero, para que un error del último no
aparezca con los anteriores ya aplicados. Un esquema con claves foráneas hacia otro que todavía
no existe no se puede planificar. Si falla el plan de un esquema que no es el primero con
cambios pendientes, queda **diferido**: se informa en el plan general. Al llegar su turno, con lo
anterior ya aplicado, se planifica, se muestra su plan con sus pasos de riesgo y se pide
confirmación como para cualquier otro (`-AutoApprove` la omite). Si se rechaza, el cmdlet termina
y dice qué esquemas quedaron aplicados. Si falla el primero, es un error.

El diferimiento cubre dos errores del plan: un objeto de otro esquema que todavía no existe (el
esquema de ese objeto debe tener cambios pendientes) y una columna que no existe (basta que algún
esquema anterior tenga cambios pendientes, porque el error no dice de qué tabla es). Si al
replanificar el error sigue, es un error real y el despliegue se detiene ahí.

### 4 bis. `-Apply` ejecuta el plan que mostró

Cada `pgschema plan` guarda además el plan en JSON (`--output-json`), que incluye la huella del
esquema en el destino. `-Apply` ejecuta ese archivo (`pgschema apply --plan`) en lugar de volver a
planificar desde los archivos. Dos consecuencias:

- lo aplicado es lo mostrado y confirmado, sentencia por sentencia;
- si el esquema cambió entre el plan y su aplicación, pgschema rechaza el plan por la huella. El
  cmdlet se detiene, dice que a ese esquema no se le aplicó nada y pide repetir la orden.

La huella es por esquema: aplicar un esquema anterior no invalida el plan guardado de los
siguientes. Los planes viven en una carpeta temporal de la sesión, fuera de la copia de trabajo, y
se borran al terminar. No hay modo para aplicar un plan de una ejecución anterior: el plan es
instantáneo y cada `-Apply` genera el suyo.

### 4 ter. Un cambio de tipo que pgschema no puede aplicar detiene `-Apply` antes de empezar

PostgreSQL no cambia el tipo de una columna que usa una vista, y pgschema no borra ni recrea las
vistas. Por cada `ALTER COLUMN ... TYPE` del plan se consulta en el destino qué vistas dependen de
la columna (`pg_depend` con `pg_rewrite`). Si hay alguna que el mismo plan no borre antes, `-Plan`
lo avisa y `-Apply` falla antes de aplicar el primer esquema. No es un freno a un cambio
destructivo: es un paso que se sabe que va a fallar y dejaría el despliegue a mitad.

### 5. Lista informativa de pasos de riesgo, sin freno

`-Plan` y `-Apply` listan aparte los pasos que pueden perder datos o acceso: `DROP` de objetos,
`DROP COLUMN`, `DROP CONSTRAINT`, cambio de tipo de columna, `REVOKE`, `TRUNCATE` y `DELETE FROM`.
No frena nada. El control es la revisión del DBA sobre el plan real; la lista solo le pone delante
lo que no debe pasar inadvertido. Un renombrado aparece como `DROP` más `ADD`, porque así lo
ejecuta pgschema.

El cuerpo de una función o de un `DO`, entre `$$` o `$nombre$`, es código que se guarda y no pasos
del plan: no se evalúa. Un `DELETE FROM` dentro de un `CREATE FUNCTION` no genera aviso.

Un freno automático se descartó porque produce falsos positivos y se acaba desactivando, y porque
la decisión de si un `DROP` es correcto es de quien conoce los datos.

### 6. Verificación posterior

Tras aplicar, un plan nuevo de cada esquema debe salir vacío. Además se consulta lo que el plan no
ve: índices inválidos y objetos con un dueño distinto de `owner_role`.

### 7. Taxonomía y retiros

Los modos son `-Init` (copia las plantillas, sin acción remota, según ADR 0002), `-Plan` y
`-Apply`. Son excluyentes; `-AutoApprove` guarda `-Apply`.

`-Bootstrap` modifica a `-Plan` y a `-Apply`: en lugar de los esquemas, trabaja sobre `init.sql`
con el administrador (roles, dueños, esquemas y permisos de esquema, que pgschema no gestiona).
Hasta la 8.1.5 era un modo propio que aplicaba directamente, la única acción remota sin plan.
Desde la 9.0.0:

- el script corre en una sola transacción que abre el cmdlet. `-Bootstrap -Plan` la deshace (un
  ensayo real, porque el script lo ejecuta psql y no hay diferencia que calcular) y
  `-Bootstrap -Apply` la confirma, con el candado de despliegue tomado;
- un script con control de transacciones propio o con `\connect` se rechaza antes de conectar;
- `-Bootstrap` solo falla nombrando las dos formas (ADR 0012: el retiro falla con mensaje claro);
- las `init_vars` viajan por el entorno del proceso y el script las recibe con `\getenv`, para
  que ninguna contraseña quede en la línea de órdenes; la salida las muestra como `***`.

Se retiran `-Dump`, `-Script` y la ejecución por WSL **sin andamiaje**: no se deja un parámetro
que falle con instrucciones. La búsqueda de uso real no encontró llamadores, y conforme al ADR
0012 sin llamadores se borra.

## Consecuencias

- Una persona y CI ejecutan el mismo comando; solo cambia el env file.
- No hay que instalar pgschema ni PostgreSQL. Cambiar de versión de pgschema es cambiar un digest
  en un commit.
- **Límite:** el token dura una hora, que es el techo de duración de un despliegue de base.
- **Límite:** cada esquema se aplica en una transacción, pero el conjunto no. Si falla el
  segundo, el primero queda aplicado; el error dice cuáles esquemas se aplicaron y cuál puede
  haber quedado a medias, y se revisa con `-Plan`.
- El candado es consultivo: no protege contra otras herramientas que escriban en la base.
- La lista de riesgo es una heurística por líneas sobre la salida de pgschema; no sustituye la
  lectura del plan.
- Una llamada a `-Dump`, `-Script` o WSL falla con el error de PowerShell por parámetro
  inexistente.
