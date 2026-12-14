# Publish-CloudRun

Despliega un servicio en Cloud Run desde su declaración versionada. Construye la imagen, crea
una revisión candidata sin tráfico, la verifica por su URL propia y solo entonces le mueve el
tráfico. Hace lo mismo a mano y en CI; lo único que cambia entre ambientes es el env file.
Las decisiones de diseño están en el ADR 0020.

## Uso

Desde la carpeta de la API (la que contiene `cloudrun.yaml`, por ejemplo `code/api`):

```powershell
Publish-CloudRun -Init                                              # genera los archivos del proyecto
Publish-CloudRun -Plan     -EnvFile .env.production                 # qué revisión se crearía; no modifica nada
Publish-CloudRun -Apply    -EnvFile .env.production                 # construye, despliega, verifica y promueve
Publish-CloudRun -Apply    -EnvFile .env.production -Traffic 10     # promueve solo el 10 %
Publish-CloudRun -Apply    -EnvFile .env.production -AutoApprove    # sin confirmación (CI)
Publish-CloudRun -Rollback -EnvFile .env.production                 # devuelve el 100 % a la revisión anterior
```

| Modo | Qué hace | Parámetros propios |
|---|---|---|
| `-Init` | Copia al directorio actual las plantillas, sin sobrescribir. No toca la red. | |
| `-Plan` | Muestra revisión, imagen, variables que cambian y tráfico. Es el modo por omisión. | `-AllowDirty` |
| `-Apply` | Construye, crea la candidata, verifica y promueve. | `-Traffic` (1 a 100, por omisión 100), `-AutoApprove`, `-AllowDirty` |
| `-Rollback` | Devuelve el 100 % del tráfico a la revisión etiquetada `anterior`. | `-AutoApprove` |

Los modos son excluyentes. `-Traffic` solo existe con `-Apply`.

## Requisitos

- **Docker**, para construir y subir la imagen.
- **gcloud**. La identidad actual necesita permiso para suplantar la cuenta de despliegue
  (`roles/iam.serviceAccountTokenCreator`). Toda llamada a Google Cloud suplanta
  `DEPLOY_SERVICE_ACCOUNT`, así que una persona y un job de CI actúan con la misma identidad.
- **git**, con al menos un commit. Lo que se despliega debe ser un commit; con cambios sin
  commit `-Apply` falla salvo `-AllowDirty`. En ese caso el nombre de la revisión lleva `-dirty`
  y su huella incluye el contenido sin commit: cada cambio da una revisión distinta.
- Módulo `powershell-yaml`.

## Archivos del proyecto

| Archivo | Se versiona | Contenido |
|---|---|---|
| `cloudrun.yaml` | sí | Identidad del servicio y forma de desplegarlo. |
| `deploy/service.yaml` | sí | El servicio completo (YAML de Knative) como plantilla. |
| `.env.example` | sí | Contrato del env file. |
| `.env`, `.env.production` | **no** | Un env file por ambiente. |

Claves de `cloudrun.yaml`:

| Clave | Obligatoria | Descripción |
|---|---|---|
| `service` | sí | Nombre del servicio y prefijo de cada revisión. |
| `template` | sí | Ruta de la plantilla del servicio. |
| `version_file` | sí | Archivo de donde se lee la versión: `pubspec.yaml` o `package.json`, o cualquier archivo de texto si se declara `version_pattern`. |
| `version_pattern` | no | Expresión regular con un grupo de captura que es la versión, para cuando la versión es una constante del código. Debe coincidir una sola vez en `version_file`. |
| `dockerfile` | no | Por omisión `Dockerfile`. |
| `context` | no | Contexto de construcción, por omisión `.`. |
| `verify` | no | Lista de rutas que la candidata debe responder con 2xx antes de recibir tráfico. Con `version: true` el campo `version` de la respuesta debe ser el desplegado. Sin lista se verifica `/`. |

### La plantilla `deploy/service.yaml`

Cada `${NOMBRE}` sale del env file. Si falta alguno, el cmdlet falla nombrándolo. Tres los pone
el cmdlet: `IMAGE` (la imagen recién subida, por digest), `REVISION` (el nombre de la revisión)
y `APP_VERSION`. La plantilla no puede declarar `traffic`: el cmdlet lo administra. Las
líneas de comentario de la plantilla no se expanden.

## Contrato del env file

| Clave | Descripción |
|---|---|
| `GCP_PROJECT` | Proyecto de Google Cloud. |
| `GCP_REGION` | Región del servicio. |
| `DEPLOY_SERVICE_ACCOUNT` | Cuenta que suplanta quien despliega. |
| `IMAGE_REPOSITORY` | Repositorio de Artifact Registry (`<region>-docker.pkg.dev/<proyecto>/<repositorio>`). |
| otras | Las que use la plantilla, por ejemplo `CLOUD_RUN_SERVICE`, `RUNTIME_SERVICE_ACCOUNT`, `CLOUDSQL_INSTANCE`, `DB_USER`. |

## Nombre de la revisión

`<servicio>-v<versión>-<commit>-<huella>`, por ejemplo `mi-api-v1-4-2-3f9a1c2-a1b2c3`. La huella
son seis caracteres del hash de la configuración generada (sin imagen ni nombre), de modo que
cambia si cambia una variable aunque el código sea el mismo. Se conoce sin construir, así que
`-Plan` y `-Apply` nombran igual a la misma revisión, y repetir `-Apply` sin cambios no crea otra.
Cloud Run admite 63 caracteres como máximo; si el nombre los supera, el cmdlet falla.

## Qué hace `-Apply`

1. Calcula la revisión. Si ya existe y ya tiene el tráfico pedido, termina sin cambios.
2. Pide confirmación (salvo `-AutoApprove`).
3. Construye la imagen, la sube con credenciales de la cuenta suplantada (en una configuración de
   Docker temporal) y la cita por digest.
4. Crea la revisión **sin tráfico**, con la etiqueta `candidata`. Conserva el reparto vivo y las
   etiquetas que no son del cmdlet (por ejemplo `beta`), con sus URLs. En el
   primer despliegue de un servicio no hay a quién dejar el tráfico: la primera revisión recibe el 100 %.
5. Verifica la candidata por su URL de etiqueta con un token de identidad cuya audiencia es la
   URL principal del servicio.
6. Mueve el tráfico a la revisión nueva (`-Traffic`, por omisión 100 %). Si una sola revisión
   tenía todo el tráfico, la etiqueta `anterior` queda en ella: es a la que vuelve `-Rollback`.

## Qué verifica

- Cada ruta de `verify` responde 2xx, con reintentos porque la revisión arranca en frío.
- Con `version: true`, la respuesta declara la versión desplegada y, si informa `revision`, la revisión esperada.

Si no verifica, el cmdlet falla y la revisión queda sin tráfico: el servicio sigue como estaba.

## En un workflow

```yaml
- name: api
  shell: pwsh
  working-directory: code/api
  run: |
    Import-Module macss-devops -Force
    Publish-CloudRun -Apply -EnvFile .env.production -AutoApprove
```

El env file llega como secreto del environment (ADR 0015). La autenticación del job no necesita
indicar cuenta de servicio: el cmdlet suplanta `DEPLOY_SERVICE_ACCOUNT`. Si la base cambia junto
con la API, ejecute `Invoke-PgSchema -Apply` antes.

## Límites conocidos

- **Primera generación de Cloud Run:** el entorno de primera generación bloquea a Dart al abrir
  el socket de Cloud SQL. Use `run.googleapis.com/execution-environment: gen2` en la plantilla.
- El servicio se declara con `gcloud run services replace`: todo lo que la plantilla no
  declara se pierde al desplegar, incluido lo que alguien cambió a mano en la consola.
- `-Rollback` solo vuelve a la revisión etiquetada `anterior`, que es una. No hay historial.
- Con `-Traffic` menor que 100 el tráfico queda repartido entre la revisión nueva y las que lo
  tenían. Para completar la adopción se repite `-Apply` con un porcentaje mayor.
- La verificación depende de que `DEPLOY_SERVICE_ACCOUNT` pueda invocar el servicio.
- El reparto vivo debe sumar 100 %; si no suma, el cmdlet falla antes de desplegar.
