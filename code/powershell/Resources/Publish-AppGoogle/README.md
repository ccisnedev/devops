# Publish-AppGoogle

Publica un Android App Bundle ya compilado y firmado en una pista de Google Play. Hace lo mismo a
mano y en CI; lo único que cambia entre ambientes es el env file. Las decisiones de diseño están
en el ADR 0028.

## Uso

Desde la carpeta del proyecto Flutter (la que contiene `pubspec.yaml`):

```powershell
Publish-AppGoogle -Plan  -EnvFile .env.production -Bundle dist/app-release.aab                # qué se publicaría; no cambia nada
Publish-AppGoogle -Apply -EnvFile .env.production -Bundle dist/app-release.aab                # pide confirmación, publica y verifica
Publish-AppGoogle -Apply -EnvFile .env.production -Bundle dist/app-release.aab -AutoApprove   # sin confirmación (CI)
```

| Modo | Qué hace | Parámetros propios |
|---|---|---|
| `-Plan` | Muestra versión local, nombre de la versión en Play Console, paquete (ruta, tamaño, SHA-256), contenido de cada pista, notas, si Google Play ya tiene el paquete y qué haría `-Apply`. Es el modo por omisión. | |
| `-Apply` | Sube el paquete, asigna la pista, confirma y lee la pista de nuevo. | `-AutoApprove` |

`-Bundle` es obligatorio y `-EnvFile` vale en los dos modos (por omisión `.env`). Sin terminal
interactiva y sin `-AutoApprove`, `-Apply` falla en vez de quedarse esperando.

## Requisitos

Una sola vez por app y cuenta:

1. **La app existe en Google Play.** El primer paquete de una app nueva se sube desde Play Console.
2. **La API está habilitada** en el proyecto de Google Cloud de la cuenta de servicio:
   `gcloud services enable androidpublisher.googleapis.com --project=my-project`.
3. **La cuenta de servicio está invitada en Play Console** (Usuarios y permisos), con acceso a la
   app y permiso para publicar en la pista: *Release apps to testing tracks* para las de prueba,
   *Release to production, exclude devices, and use Play App Signing* para producción.
4. **Quien ejecuta puede suplantarla:** `roles/iam.serviceAccountTokenCreator` sobre la cuenta,
   para la persona o para la identidad federada de CI.

En la máquina hace falta **gcloud** con sesión iniciada. No se usan claves de cuentas de servicio.

## Contrato del env file

| Clave | Obligatoria | Descripción |
|---|---|---|
| `DEPLOY_SERVICE_ACCOUNT` | sí | Cuenta de servicio que se suplanta. |
| `PLAY_PACKAGE_NAME` | sí | Nombre del paquete, por ejemplo `com.example.app`. |
| `PLAY_TRACK` | sí | Pista: `production`, `beta`, `alpha`, la interna o una con nombre propio. No tiene valor por omisión. |
| `PLAY_RELEASE_STATUS` | no | `completed` (por omisión) o `draft`. |
| `PLAY_RELEASE_NOTES_DIR` | no | Carpeta con las notas, relativa a la carpeta del proyecto. |

```dotenv
DEPLOY_SERVICE_ACCOUNT=deploy@my-project.iam.gserviceaccount.com
PLAY_PACKAGE_NAME=com.example.app
PLAY_TRACK=production
PLAY_RELEASE_STATUS=completed
PLAY_RELEASE_NOTES_DIR=store/release-notes
```

**Nombre de la pista interna.** La documentación de Google la llama `qa`; otras herramientas usan
`internal`. `-Plan` lista las pistas con el nombre que da la API para la app: ese es el valor que
va en `PLAY_TRACK`. Si no coincide con ninguna, el cmdlet se detiene antes de subir y las muestra.

## Compilar el paquete

`Invoke-FlutterBuild -AppBundle` compila el bundle, comprueba que no esté firmado con la clave de
debug, lo deja en `release/` y devuelve su ruta (ADR 0032):

```powershell
$aab = Invoke-FlutterBuild -AppBundle -EnvFile .env.production
Publish-AppGoogle -Plan -EnvFile .env.production -Bundle $aab
```

Al compilar con el mismo env file, las claves de Google Play llegan a la app como dart-defines,
porque solo se excluyen las `MACSS_*` (ADR 0018). No son secretos.

## Notas de la versión

Un archivo de texto en UTF-8 por idioma, con la etiqueta BCP 47 como nombre:

```text
store/release-notes/
├── es-419.txt
└── en-US.txt
```

Máximo 500 caracteres por idioma (un emoji cuenta como uno). Un archivo que se pasa, está vacío o
no es UTF-8 hace fallar `-Plan` y `-Apply` antes de llamar a Google. Los archivos que no son
`.txt` se ignoran.

## Qué hace `-Apply`

1. Comprueba env file, `pubspec.yaml`, paquete y notas. Lee las pistas y muestra el plan.
2. Si la pista ya tiene ese código de versión, termina con éxito sin subir. Si está en otra
   pista, dice en cuál y falla: no promueve entre pistas. Si la pista de destino tiene un código
   mayor que el local, en cualquier estado, falla: Google aceptaría el cambio y reemplazaría la
   versión por una anterior. Un código mayor en otra pista no lo impide.
3. Pide confirmación (salvo `-AutoApprove`).
4. Abre una edición y vuelve a comprobar las pistas.
5. Sube el paquete. Un corte se reanuda desde lo que Google ya guardó.
6. Comprueba que el código de versión que leyó Google es el de `pubspec.yaml` (`version: 1.4.2+37`
   es el 37) y que el SHA-256 es el del archivo local.
7. Asigna la pista con su estado y sus notas, y confirma la edición. La versión se llama
   `37 (1.4.2)` en Play Console: código de versión y nombre, como las que se crean a mano.
8. Lee la pista de nuevo y comprueba código de versión y estado.

Si Google Play ya tiene un paquete con ese código y no está en ninguna pista, el plan lo dice y la
publicación sigue: un archivo idéntico se reutiliza. Si el SHA-256 es otro, avisa que Google
probablemente lo rechace.

Si algo falla antes de confirmar, descarta la edición y la app queda como estaba. Si la
confirmación queda sin respuesta, lee la pista para saber si se aplicó.

## Hasta dónde llega

El cmdlet termina cuando Google recibe los cambios. Con `completed`, Google los revisa y **los
publica solo al aprobarlos**, salvo que la app tenga activada la **publicación administrada** en
Play Console (Descripción general de la publicación); entonces los libera una persona. La API no
informa si está activada, así que el cmdlet no puede comprobarlo. Con `draft` queda un borrador
que se lanza desde Play Console.

## Errores frecuentes

| Mensaje | Qué hacer |
|---|---|
| La API de Google Play no está habilitada | Ejecutar el `gcloud services enable` que muestra el mensaje y esperar unos minutos. |
| La cuenta no tiene acceso a la app | Invitarla en Play Console, Usuarios y permisos. |
| Google Play no encuentra la app | Revisar `PLAY_PACKAGE_NAME`; si es nueva, subir el primer paquete desde Play Console. |
| La app nunca se ha publicado | Usar `PLAY_RELEASE_STATUS=draft` y completar la primera publicación en Play Console. |
| Ya hay cambios en revisión | Esperar a que termine la revisión o cancelarla en Play Console. |
| La pista ya tiene un código de versión mayor | Subir el número de compilación en `pubspec.yaml` y compilar de nuevo. Si el mayor es un borrador que sobra, descartarlo en Play Console. |
| Ese código de versión ya se usó | Subir el número de compilación en `pubspec.yaml` y compilar de nuevo. |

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
  # ... instalar Java y Flutter, y dejar la clave de subida en android/key.properties ...
  - name: google-play
    shell: pwsh
    working-directory: code/app
    run: |
      Import-Module macss-devops -Force
      $aab = Invoke-FlutterBuild -AppBundle -EnvFile .env.production
      Publish-AppGoogle -Apply -EnvFile .env.production -Bundle $aab -AutoApprove
```

El env file llega como secreto del environment (ADR 0015).

## Límites conocidos

- Google admite una edición abierta por cuenta y app. `-Plan` abre una para leer las pistas: no lo
  ejecute mientras un `-Apply` con la misma cuenta esté en curso, porque lo invalida. Un cambio en
  Play Console durante `-Apply` también invalida la edición.
- Si la pista tiene una versión en borrador, en lanzamiento gradual o detenida, la publicación
  puede reemplazarla. El plan lo avisa.
- Fuera de alcance: compilar y firmar, subir el mapping y los símbolos nativos, lanzamientos
  graduales, promover entre pistas, la ficha de la tienda y la App Store.
