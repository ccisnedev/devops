# ADR 0021: Publish-FirebaseHosting, identidad de la CLI de Firebase y versión publicada

**Estado:** Propuesto (2026-12-15)

**Relacionada con:** ADR 0002 (taxonomía Plan/Apply), ADR 0015 (el env file llega a CI como
secreto del environment), ADR 0018 (dart-defines desde el env file), ADR 0020 (Publish-CloudRun).

## Contexto

Una web Flutter en Firebase Hosting se publicaba con órdenes sueltas (`flutter build web` y
`firebase deploy`), fuera del contrato `-Plan` / `-Apply` / `-EnvFile`. Hacen falta dos cosas
que los ADR anteriores no cubren:

1. **Con qué identidad publica la CLI de Firebase.** `firebase deploy` no acepta
   `--impersonate-service-account` como gcloud. La CLI elige credenciales en este orden (código
   de `requireAuth` en firebase-tools 15): `--token`, `FIREBASE_TOKEN`, la sesión guardada de
   `firebase login` y, por último, Application Default Credentials (ADC) mediante
   google-auth-library. La documentación de la CLI recomienda ADC para CI y declara
   `FIREBASE_TOKEN` y `login:ci` obsoletos.
2. **Cómo sabe `-Plan`, sin compilar, qué está publicado.** Hosting no guarda la versión de la
   app ni el commit.

## Decisión

### 1. La CLI de Firebase usa ADC, aislada de `firebase login` y de `FIREBASE_TOKEN`

El cmdlet ejecuta `firebase` con un entorno propio:

- `GOOGLE_APPLICATION_CREDENTIALS` apunta a las credenciales elegidas (punto 2).
- `FIREBASE_TOKEN` se quita del proceso.
- `XDG_CONFIG_HOME` apunta a una carpeta temporal vacía. Ahí busca la CLI (configstore) la
  sesión de `firebase login`; vacía, la CLI pasa a ADC.

El entorno se restaura al terminar y la carpeta temporal se borra. Así la identidad que publica
es la misma en la máquina de cualquier persona y en CI, aunque alguien tenga `firebase login`
hecho con otra cuenta.

### 2. Con `DEPLOY_SERVICE_ACCOUNT`, las ADC se envuelven en una suplantación

Si el env file define `DEPLOY_SERVICE_ACCOUNT`, el cmdlet escribe en esa carpeta temporal un
archivo de tipo `impersonated_service_account` cuyas `source_credentials` son las ADC de quien
ejecuta:

```json
{
  "type": "impersonated_service_account",
  "service_account_impersonation_url": "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/<cuenta>:generateAccessToken",
  "delegates": [],
  "source_credentials": { "...": "las ADC tal cual" }
}
```

Es el mismo formato que deja `gcloud auth application-default login
--impersonate-service-account`, y google-auth-library (9.15 en firebase-tools 15) lo convierte
en un cliente `Impersonated` sobre cualquier origen: `authorized_user` (persona),
`external_account` (identidad federada de CI) o una clave. Se comprobó sin red cargando el
archivo con la librería que trae firebase-tools. Si las ADC ya suplantan esa misma cuenta, se
usan sin envolver. Sin `DEPLOY_SERVICE_ACCOUNT`, la CLI usa las ADC tal cual.

Las ADC salen de donde las busca google-auth-library: `GOOGLE_APPLICATION_CREDENTIALS` (CI con
`google-github-actions/auth`) o el archivo conocido de gcloud (`%APPDATA%\gcloud` en Windows,
`~/.config/gcloud` en otros sistemas). Si no hay, `-Apply` falla antes de compilar y dice
`gcloud auth application-default login`.

Las consultas del plan y de la verificación usan `gcloud auth print-access-token`, con
`--impersonate-service-account` si hay cuenta, igual que Publish-CloudRun. Sin cuenta, la
petición declara el proyecto del env file como proyecto de cuota (`x-goog-user-project`).

**Alternativas descartadas:**

- *Un token de acceso de gcloud entregado a la CLI.* firebase-tools no tiene una forma
  soportada de recibir un token de acceso; solo un *refresh token* (`--token`,
  `FIREBASE_TOKEN`), que es justo lo que se quiere evitar.
- *Publicar con la API REST de Hosting sin la CLI.* Obliga a reimplementar `firebase deploy`
  (traducir `firebase.json`, subir archivos por hash, finalizar y liberar la versión), y lo que
  no está en `firebase.json` dejaría de ser la fuente de verdad.

**Consecuencia:** una persona necesita ADC además de su sesión de gcloud
(`gcloud auth application-default login`), una sola vez. En CI no hace falta nada nuevo:
`google-github-actions/auth` ya deja `GOOGLE_APPLICATION_CREDENTIALS`.

### 3. La versión publicada se lee de la release del canal live

`-Apply` publica con `firebase deploy --message "<marca>"`, y la CLI guarda ese texto como
mensaje de la release. La marca es:

```text
macss-devops version=<versión de pubspec.yaml> commit=<commit corto> config=<huella>
```

- `version` es la de `pubspec.yaml` sin el número de compilación.
- `commit` es el commit corto de HEAD; con `-AllowDirty` y cambios sin commit,
  `<commit>-dirty-<huella del contenido sin commit>`, la misma huella que usa Publish-CloudRun.
- `config` son seis caracteres del SHA-256 de los dart-defines (nombres y valores). Cambiar un
  valor del env file con el mismo commit cambia lo compilado, y el plan no debe decir "sin
  cambios". Es un hash: no revela los valores.

`-Plan` lee el canal con la API REST de Hosting (`GET
v1beta1/projects/<proyecto>/sites/<sitio>/channels/live`), que devuelve la URL del canal y su
release actual con el mensaje y la versión de Hosting. Si la marca coincide entera con la local,
no hay nada que publicar. Si la release no tiene marca (se publicó por otro medio), la versión
sale del `version.json` que Flutter deja en el sitio y el commit queda desconocido, así que el
plan propone publicar. Sin release, el plan dice "sin versión conocida", sin error.

El mensaje de la release también se ve en el historial de versiones de la consola de Firebase.

### 4. Lo que publica y cómo se verifica

- El env file da `GCP_PROJECT`, `FIREBASE_HOSTING_TARGET` y, opcional,
  `DEPLOY_SERVICE_ACCOUNT`. Esas tres claves no llegan al build como dart-defines: dicen dónde se
  publica, no cómo se comporta la app. El contrato del `.env.example` (ADR 0018 §8) se comprueba
  con el env file completo.
- `FIREBASE_HOSTING_TARGET` nombra una entrada de `hosting` de `firebase.json` por su `target`
  o su `site`. Con `target`, el sitio sale de `.firebaserc` para el proyecto del env file y debe
  ser uno solo: `--only hosting:<target>` publicaría todos los sitios del target.
- La entrada debe publicar `build/web`. El cmdlet compila con `flutter build web --release` y
  los defines por `--dart-define-from-file` (la lógica de `Invoke-FlutterBuild`, sin mover la
  carpeta a `release/` como hace este, porque `firebase.json` publica `build/web`).
- La verificación lee de nuevo la release viva (debe ser la marca recién publicada), pide `/`
  (200) y `version.json` (la versión nueva), con reintentos. Si falla, el cmdlet termina con
  error y da la orden para volver a la versión que estaba publicada:
  `firebase hosting:clone <sitio>@<versión anterior> <sitio>:live --project <proyecto>`.

## Roles de IAM

La identidad que publica (la cuenta de `DEPLOY_SERVICE_ACCOUNT`, o la de quien ejecuta si no hay):

- `roles/firebasehosting.admin` (Firebase Hosting Admin), en el proyecto. Incluye
  `firebasehosting.sites.update`, que la CLI exige para publicar, y `firebasehosting.sites.get`,
  que usa el plan. No hay un rol predefinido más acotado que permita publicar.
- `roles/serviceusage.apiKeysViewer` (API Keys Viewer), que la documentación de roles de
  Firebase pide para publicar con la CLI.

Quien ejecuta (persona o identidad federada), si hay `DEPLOY_SERVICE_ACCOUNT`:

- `roles/iam.serviceAccountTokenCreator` sobre esa cuenta, como en Publish-CloudRun.

Opcional: `roles/serviceusage.serviceUsageConsumer` para la identidad que publica evita el aviso
de la CLI cuando no puede comprobar que la API de Hosting está habilitada. Sin
`DEPLOY_SERVICE_ACCOUNT`, la consulta del plan declara proyecto de cuota y necesita
`serviceusage.services.use` en el proyecto (incluido en ese rol). Rewrites hacia Cloud Run o
Functions pueden pedir permisos de lectura de esos productos.

## Consecuencias

- La misma orden publica a mano y en CI; solo cambia el env file.
- Un sitio publicado fuera del cmdlet se reconoce por su `version.json`, pero la primera
  publicación con el cmdlet siempre se propone, porque no se sabe qué commit tiene.
- Si alguien publica a mano con un mensaje que imite la marca, el plan le creerá.
- Fuera de alcance: canales de vista previa, un modo `-Rollback`, crear sitios, administrar IAM
  y otros productos de Firebase.
