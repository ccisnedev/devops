# Publish-FirebaseHosting

Compila una web Flutter y la publica en un sitio de Firebase Hosting. Hace lo mismo a mano y en
CI; lo único que cambia entre ambientes es el env file. Las decisiones de diseño están en el
ADR 0021.

## Uso

Desde la carpeta del proyecto Flutter (la que contiene `pubspec.yaml`, `firebase.json` y
`.firebaserc`):

```powershell
Publish-FirebaseHosting -Plan  -EnvFile .env.production                # qué está publicado y si hay cambios; no modifica nada
Publish-FirebaseHosting -Apply -EnvFile .env.production                # compila, pide confirmación, publica y verifica
Publish-FirebaseHosting -Apply -EnvFile .env.production -AutoApprove   # sin confirmación (CI)
```

| Modo | Qué hace | Parámetros propios |
|---|---|---|
| `-Plan` | Muestra proyecto, sitio, versión local, versión publicada en `live` y si hay cambios. No compila. Es el modo por omisión. | `-AllowDirty` |
| `-Apply` | Compila en modo release, publica solo el target y verifica el sitio. | `-AutoApprove`, `-AllowDirty` |

`-EnvFile` vale en los dos modos (por omisión `.env`). Sin terminal interactiva y sin
`-AutoApprove`, `-Apply` falla en vez de quedarse esperando.

## Requisitos

- **flutter**, **firebase** (firebase-tools) y **gcloud** en el PATH. Si falta alguna, el cmdlet
  falla nombrándola antes de compilar.
- **git**, con al menos un commit. Lo que se publica debe ser un commit; con cambios sin commit
  `-Apply` falla salvo `-AllowDirty`.
- **Application Default Credentials** para la CLI de Firebase (ADR 0021):
  - a mano, una sola vez: `gcloud auth application-default login`;
  - en CI, `google-github-actions/auth`, que deja `GOOGLE_APPLICATION_CREDENTIALS`.

  No se usa `firebase login` ni `FIREBASE_TOKEN`: el cmdlet los ignora aunque existan.

## Archivos del proyecto

| Archivo | Se versiona | Contenido |
|---|---|---|
| `pubspec.yaml` | sí | La versión que se publica (`version: 1.4.2+3` publica `1.4.2`). |
| `firebase.json` | sí | Cabeceras, rewrites y la entrada de Hosting del target. El cmdlet no lo modifica. |
| `.firebaserc` | sí | Qué sitio corresponde a cada target en cada proyecto. El cmdlet no lo modifica. |
| `.env.example` | sí | Contrato del env file (ADR 0018 §8). |
| `.env`, `.env.production` | **no** | Un env file por ambiente. |

La entrada de Hosting debe publicar `build/web`:

```json
{
  "hosting": [
    { "target": "web", "public": "build/web", "rewrites": [ { "source": "**", "destination": "/index.html" } ] }
  ]
}
```

```json
{
  "projects": { "default": "mi-proyecto" },
  "targets": { "mi-proyecto": { "hosting": { "web": ["mi-sitio"] } } }
}
```

El mapeo se crea con `firebase target:apply hosting web mi-sitio --project mi-proyecto`. Un
target debe apuntar a un solo sitio. También vale una entrada con `"site": "mi-sitio"` en vez de
`target`; entonces `FIREBASE_HOSTING_TARGET=mi-sitio`.

## Contrato del env file

| Clave | Obligatoria | Descripción |
|---|---|---|
| `GCP_PROJECT` | sí | Proyecto de Firebase y Google Cloud. |
| `FIREBASE_HOSTING_TARGET` | sí | Target (o sitio) de `firebase.json` que se publica, con `--only hosting:<target>`. |
| `DEPLOY_SERVICE_ACCOUNT` | no | Cuenta que se suplanta para publicar. Sin ella se usa la identidad actual. |
| otras | | Dart-defines del build (ADR 0018), por ejemplo `API_URL` o `MACSS_FLUTTER_FLAVOR`. |

Las tres primeras no llegan al JavaScript publicado. Las demás sí, y se pueden leer en el sitio:
las claves con nombre de secreto (`KEY`, `SECRET`, `PASSWORD`) producen un aviso. El cmdlet
muestra el proyecto y el sitio, y de los dart-defines solo los nombres.

```dotenv
GCP_PROJECT=mi-proyecto
FIREBASE_HOSTING_TARGET=web
DEPLOY_SERVICE_ACCOUNT=despliegue-web@mi-proyecto.iam.gserviceaccount.com
API_URL=https://api.example.com
```

## Cómo sabe qué está publicado

`-Apply` deja en el mensaje de la release una marca:

```text
macss-devops version=1.4.2 commit=3f9a1c2 config=a1b2c3
```

`config` es una huella de los dart-defines. `-Plan` lee la release del canal `live` con la API
REST de Hosting y compara la marca con la local. Si coincide entera, no hay cambios y `-Apply`
termina con éxito sin compilar. Si el sitio se publicó por otro medio, la versión sale del
`version.json` que deja Flutter y se propone publicar, porque no se sabe qué commit tiene. Un
sitio sin publicaciones se informa como "sin versión conocida".

## Qué hace `-Apply`

1. Comprueba archivos, claves, herramientas, árbol limpio, contrato del `.env.example` y ADC.
2. Si la marca publicada es la local, termina sin cambios.
3. Pide confirmación (salvo `-AutoApprove`).
4. `flutter build web --release --dart-define-from-file=<temporal>`. Si falla, no publica nada.
5. `firebase deploy --only hosting:<target> --project <proyecto> --message <marca> --non-interactive`,
   con las ADC (suplantando `DEPLOY_SERVICE_ACCOUNT` si está), sin `FIREBASE_TOKEN` y sin la
   sesión de `firebase login`.
6. Verifica: la release viva es la nueva, `/` responde 200 y `version.json` declara la versión.
   Si no verifica, falla y da la orden para volver atrás.

## Volver a la versión anterior

El mensaje de error trae la orden exacta, con la versión de Hosting que estaba publicada:

```powershell
firebase hosting:clone mi-sitio@<version-anterior> mi-sitio:live --project mi-proyecto
```

También se puede hacer en la consola de Firebase: Hosting, historial de versiones, Restaurar.

## Roles de IAM mínimos

| Identidad | Rol | Para qué |
|---|---|---|
| La que publica (`DEPLOY_SERVICE_ACCOUNT`, o quien ejecuta si no hay) | `roles/firebasehosting.admin` | Publicar (`firebasehosting.sites.update`) y leer el canal `live` en el plan. |
| La que publica | `roles/serviceusage.apiKeysViewer` | Lo pide la documentación de Firebase para publicar con la CLI. |
| Quien ejecuta, si hay `DEPLOY_SERVICE_ACCOUNT` | `roles/iam.serviceAccountTokenCreator` sobre esa cuenta | Suplantarla (gcloud y la CLI de Firebase). |

Opcional: `roles/serviceusage.serviceUsageConsumer` para la que publica evita un aviso de la CLI
al comprobar que la API de Hosting está habilitada; sin `DEPLOY_SERVICE_ACCOUNT`, la consulta del
plan lo necesita porque declara el proyecto de cuota. Rewrites hacia Cloud Run o Functions
pueden pedir permisos de lectura de esos productos.

## En un workflow

```yaml
permissions:
  contents: read
  id-token: write

steps:
  - uses: actions/checkout@v5
  - uses: google-github-actions/auth@v2
    with:
      workload_identity_provider: ${{ vars.WORKLOAD_IDENTITY_PROVIDER }}
  - uses: google-github-actions/setup-gcloud@v2
  - uses: subosito/flutter-action@v2
  - run: npm install -g firebase-tools
  - name: web
    shell: pwsh
    working-directory: code/app
    run: |
      Import-Module macss-devops -Force
      Publish-FirebaseHosting -Apply -EnvFile .env.production -AutoApprove
```

El env file llega como secreto del environment (ADR 0015). La autenticación del job no necesita
indicar cuenta de servicio: el cmdlet suplanta `DEPLOY_SERVICE_ACCOUNT`.

## Límites conocidos

- La entrada de Hosting debe publicar `build/web`.
- Una persona necesita ADC (`gcloud auth application-default login`), además de su sesión de
  gcloud.
- Si alguien publica a mano con un mensaje que imite la marca, el plan le creerá.
- Fuera de alcance: canales de vista previa, `-Rollback`, crear sitios, administrar IAM y otros
  productos de Firebase.
