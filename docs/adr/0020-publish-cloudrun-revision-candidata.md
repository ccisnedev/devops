# ADR 0020: Publish-CloudRun, servicio declarado y revisión candidata verificada antes del tráfico

**Estado:** Propuesto (2026-12-10)

**Relacionada con:** ADR 0002 (taxonomía Init/Plan/Apply), ADR 0015 (el env file llega a CI como
secreto del environment), ADR 0019 (Invoke-PgSchema 2).

## Contexto

Se necesita desplegar APIs en Cloud Run con el mismo comando a mano y en CI. Un despliegue con
`gcloud run deploy` mueve el tráfico en el mismo paso en que crea la revisión: si la revisión
está rota, ya atiende usuarios. Tampoco queda escrito en el repositorio cómo es el servicio, y
el nombre autogenerado de la revisión no dice qué versión ni qué configuración contiene.

## Decisión

### 1. El servicio se declara completo en un YAML versionado

`deploy/service.yaml` es el servicio de Knative completo, como plantilla. Los `${NOMBRE}` salen
del env file; `IMAGE`, `REVISION` y `APP_VERSION` los pone el cmdlet. `cloudrun.yaml` guarda la
identidad del servicio, el archivo de versión y las rutas que se verifican. El servicio se aplica
con `gcloud run services replace`. La plantilla no puede declarar `traffic`: el cmdlet lo
administra y la rechaza si lo hace.

### 2. El nombre de la revisión lleva versión, commit y huella de la configuración

`<servicio>-v<versión>-<commit>-<huella>`, con la huella de seis caracteres tomada del SHA-256 del
YAML generado sin imagen ni nombre. La versión viene de `pubspec.yaml` o `package.json`, el
commit cubre el código y la huella cubre la configuración (una variable o la versión de un
secreto). Se conoce antes de construir, así que `-Plan` y `-Apply` nombran igual y repetir
`-Apply` sin cambios no crea otra revisión. Con cambios sin commit el commit lleva `-dirty`,
`-Apply` exige `-AllowDirty` y la huella incluye el contenido sin commit (el diff contra HEAD y
los archivos sin seguimiento), porque ahí el commit ya no identifica el código. El nombre cumple las reglas de Cloud Run (minúsculas, dígitos y
guiones, hasta 63 caracteres); si las supera, el cmdlet falla.

### 3. La imagen se cita por digest

Se construye con una etiqueta `<versión>-<commit>`, se sube con credenciales de la cuenta
suplantada en una configuración de Docker temporal (la sesión de Docker de quien despliega no se
toca) y la revisión referencia `repositorio/servicio@sha256:...`. Lo que corre es exactamente lo
que se subió, aunque la etiqueta se mueva.

### 4. Candidata sin tráfico, verificación, promoción

1. Se crea la revisión con 0 % de tráfico y la etiqueta `candidata`, que le da una URL propia.
   Se conserva el reparto vivo, y con él las etiquetas ajenas al cmdlet: el bloque `traffic` se
   reemplaza entero, así que cada etiqueta viva se vuelve a escribir.
2. Se verifica por esa URL: cada ruta de `verify` debe responder 2xx, y con `version: true` el
   campo `version` debe ser el desplegado. Se usa un token de identidad de la cuenta suplantada
   cuya audiencia es la **URL principal** del servicio, porque Cloud Run valida el token contra
   esa URL también cuando la petición entra por la de una etiqueta.
3. Si no verifica, el cmdlet falla y la revisión queda sin tráfico: el servicio sigue como estaba.
4. Si verifica, se mueve el tráfico (`-Traffic`, 1 a 100, por omisión 100). Si una sola revisión
   tenía el 100 %, queda marcada con la etiqueta `anterior`.

`-Rollback` devuelve el 100 % a la revisión etiquetada `anterior`, sin construir ni verificar. Si
no hay etiqueta falla; si esa revisión ya tiene todo el tráfico, no hace nada.

### 5. La primera revisión de un servicio recibe el 100 %

Cuando el servicio no existe no hay a quién dejarle el tráfico, y un servicio sin tráfico no
puede verificarse por su URL. La primera revisión recibe el 100 % y la etiqueta `candidata`.

### 6. Toda llamada a Google Cloud suplanta la cuenta de despliegue

Es la cuenta `DEPLOY_SERVICE_ACCOUNT` del env file. Una persona y un job de CI actúan con la
misma identidad y no se pasa ninguna clave.

## Consecuencias

- Una revisión rota no recibe usuarios; el costo es una revisión sin tráfico que queda en el
  servicio.
- Cada revisión se identifica por lo que contiene, y un `-Plan` muestra las variables que cambian
  respecto del servicio vivo.
- **Límite:** `replace` reemplaza el servicio completo: lo que la plantilla no declara se pierde,
  incluido lo cambiado a mano en la consola.
- **Límite:** `-Rollback` solo conoce una revisión anterior (la etiquetada); no hay historial.
- **Límite:** el entorno de primera generación de Cloud Run bloquea a Dart al abrir el socket de
  Cloud SQL. Los servicios que lo usen declaran `run.googleapis.com/execution-environment: gen2`.
- La verificación exige que la cuenta de despliegue pueda invocar el servicio.
