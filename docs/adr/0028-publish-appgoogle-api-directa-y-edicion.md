# ADR 0028: Publish-AppGoogle, publicación en Google Play con la API y una sola edición

**Estado:** Propuesto (2026-12-27)

**Relacionada con:** ADR 0002 (taxonomía Plan/Apply), ADR 0010 (destino en el env file), ADR 0015
(el env file llega a CI como secreto del environment), ADR 0020 y ADR 0021 (identidad por
suplantación), issue #175.

## Contexto

Las apps Android se publicaban a mano en Play Console: elegir la pista, subir el `.aab`, pegar las
notas y enviar a revisión. Es el último paso de una entrega que en lo demás es automática, y el que
menos evidencia deja: nada registra qué paquete se subió, a qué pista ni con qué notas.

La Google Play Developer API v3 permite hacerlo con *ediciones*: una edición es una copia de
trabajo de la app, y lo que se cambia en ella no se ve hasta confirmarla.

## Decisión

### 1. La API se llama directamente, sin fastlane ni bundletool

Son seis operaciones REST: abrir la edición, leer las pistas, subir el paquete, asignar la pista,
confirmar y descartar. Fastlane añadiría Ruby y sus dependencias a cada máquina y runner, y
bundletool, Java, solo para leer el código de versión que Google ya devuelve al subir. El módulo
sigue necesitando solo PowerShell y gcloud.

Se usa `HttpClient` y no `Invoke-WebRequest`: la subida reanudable responde 308 (*Resume
Incomplete*), que `Invoke-WebRequest` trata como una redirección. Funciona igual en Windows
PowerShell 5.1 y en PowerShell 7.

### 2. Identidad sin claves

El token se pide con `gcloud auth print-access-token --impersonate-service-account=<cuenta>
--scopes=https://www.googleapis.com/auth/androidpublisher`. Sirve para una persona con su sesión y
para un job con identidad federada, y no deja ninguna clave en disco. `DEPLOY_SERVICE_ACCOUNT` es
obligatoria: Play Console da acceso a cuentas concretas, y la que publica debe ser siempre la misma.
El token no se imprime y se renueva antes de la transacción y después de subir.

### 3. El destino sale del env file

`PLAY_PACKAGE_NAME`, `PLAY_TRACK`, `PLAY_RELEASE_STATUS` y `PLAY_RELEASE_NOTES_DIR`. No llevan el
prefijo `MACSS_DEPLOY_` de la ADR 0010: ese prefijo marca las claves que no deben viajar al
servidor, y aquí no hay servidor. Siguen el criterio de los otros destinos de Google
(`GCP_PROJECT`, `FIREBASE_HOSTING_TARGET`). La pista no tiene valor por omisión.

### 4. `-Apply` es una transacción, con el plan fuera de ella

- El plan se lee en una edición propia que se descarta. Mientras se espera la confirmación de la
  persona no hay ninguna abierta, porque cualquier cambio en Play Console la invalidaría.
- La transacción abre otra edición y repite la decisión: si ya no corresponde publicar, no sube nada.
- Antes de confirmar se compara el código de versión que leyó Google con el número de compilación
  de `pubspec.yaml`, y el SHA-256 que calculó con el del archivo local.
- La versión lleva un nombre explícito, `<código> (<nombre>)`, por ejemplo `37 (1.4.2)`: el que
  tienen las creadas a mano en Play Console. Sin él, la API usaría solo el nombre de la versión.
- Cualquier fallo previo a la confirmación descarta la edición.
- Si la confirmación queda sin respuesta (corte o 5xx) no se sabe si se aplicó. Se lee la pista: si
  muestra la versión, terminó bien; si no, el error lo dice y pide ejecutar `-Plan` antes de repetir.

### 5. Un código de versión menor no reemplaza a uno mayor

La API acepta asignar a una pista un código menor que el que ya tiene: se reprodujo en una pista de
prueba, y la edición se confirmó sin error. En producción habría cambiado la versión actual por una
anterior. Si la pista de destino tiene un código mayor que el local, en cualquier estado, `-Plan`
informa que `-Apply` se detendría y `-Apply` falla antes de abrir la transacción. Un borrador también
cuenta: si sobra, se descarta en Play Console.

Solo se compara con la pista de destino. Que producción tenga un código menor que una pista de
prueba es lo normal, y comparar con todas impediría publicar una corrección.

### 6. El plan dice si Google Play ya tiene el paquete

`-Plan` lee también `edits.bundles.list`. Un código que ya se subió y no está en ninguna pista (por
ejemplo, porque se quitó de una) no detiene la publicación: Google acepta subir de nuevo un archivo
idéntico y devuelve el mismo código y el mismo SHA-256. Por eso el error de código ya usado no sirve
como protección. El plan compara el SHA-256 y avisa si el archivo es otro. Si la lista no se puede
leer, lo dice y sigue: es informativa.

### 7. La subida es reanudable y por partes

Un paquete pesa entre 60 y 150 MB. Google recomienda la subida reanudable para archivos grandes y
la simple solo hasta unos 5 MB. Dentro de la reanudable, su guía prefiere un solo envío y reserva
las partes para cuando hay un límite de tiempo por petición. Es este caso: `HttpClient` limita la
petición completa, así que un envío único obligaría a un tiempo límite de decenas de minutos, que
tampoco detectaría una conexión detenida.

Partes de 8 MiB con 300 segundos cada una admiten conexiones desde unos 0,25 Mbps, y un paquete
de 150 MB son 19 peticiones. Un corte o un 5xx espera (1, 2, 4, 8 y 16 segundos), pregunta cuánto
se guardó y sigue desde ahí; se rinde tras varios fallos seguidos sin avanzar. Un 4xx no se
reintenta. La referencia de `edits.bundles.upload` recomienda al menos dos minutos de tiempo límite.

### 8. Una revisión en curso no se cancela

`edits.commit` cancela por omisión los cambios que estén en revisión y envía todo de nuevo. El
cmdlet confirma con `changesInReviewBehavior=ERROR_IF_IN_REVIEW`: si hay una revisión en curso,
falla y lo decide una persona. No usa `changesNotSentForReview`: cuando Google lo exige (por
ejemplo, tras un rechazo), el cmdlet falla y remite a Play Console.

### 9. Termina cuando Google recibe los cambios

Liberar a los usuarios es una decisión humana. El cmdlet no promueve entre pistas, no detiene
versiones ni cambia porcentajes. Pero esa decisión solo existe si la app tiene activada la
publicación administrada: sin ella, Google publica al aprobar. La API no informa si está activada,
y el plan lo advierte.

## Límites de la API

- El primer paquete de una app nueva se sube desde Play Console: la API solo opera sobre apps con
  al menos un paquete.
- Una app que nunca se ha publicado solo acepta versiones con estado `draft`.
- Cada cuenta puede tener una sola edición abierta. Abrir otra invalida la anterior, también la de
  un `-Plan` sobre un `-Apply` en curso. Confirmar una edición, o cambiar algo en Play Console,
  invalida todas las de la app.
- No expone si la publicación administrada está activada.

## Lo que la documentación no resuelve

- **Nombre de la pista interna.** La guía de pistas la llama `qa`; el uso extendido es `internal`.
  El cmdlet no traduce: compara `PLAY_TRACK` con los nombres que devuelve `edits.tracks.list`, que
  incluye las pistas vacías, y si no está se detiene y los muestra.
- **Versiones que la actualización de la pista no cita.** La referencia dice que `releases` son
  "los cambios deseados" y que `versionCodes` debe incluir los códigos que se quieran conservar de
  versiones anteriores, sin precisar qué pasa con un borrador o un lanzamiento gradual previos.
  El cmdlet envía solo la versión nueva, como los ejemplos de Google, y el plan avisa si había una
  sin completar.
- **Largo máximo del nombre de la versión.** Ni la referencia de `edits.tracks` ni la ayuda de Play
  Console lo indican, así que el cmdlet no comprueba ninguno. Si Google rechazara el nombre, el
  error llegaría al asignar la pista, antes de confirmar, y la edición se descartaría.
- **URI de la subida reanudable.** El documento de descubrimiento la declara en
  `/resumable/upload/...`; la guía de subida usa `/upload/...?uploadType=resumable`. Se sigue la
  guía, que es también lo que usa el cliente oficial de Go.
- **Textos de error.** `SERVICE_DISABLED` y `CHANGES_ALREADY_IN_REVIEW` llegan con un `reason`
  estable, y el segundo está documentado. La app nunca publicada, el código de versión ya usado, el
  paquete inexistente y el envío manual a revisión se reconocen por el texto del mensaje, que no
  está documentado. Si cambia, el error sigue mostrando lo que respondió Google.
- **Lectura tras confirmar.** No está documentado qué estado copia una edición nueva. Comprobado: un
  borrador recién confirmado aparece, y una versión `completed` enviada a producción aparece también
  mientras Google la revisa, antes de publicarse. La pista leída describe entonces lo enviado, no lo
  que ya reciben los usuarios; para distinguirlos está `applications.tracks.releases.list`, que
  informa el estado de revisión de cada versión.

## Comprobado con la API real

- El token suplantado funciona, y el acceso de una cuenta recién invitada en Play Console se hizo
  efectivo en minutos.
- `-Plan`, la repetición sin cambios, y las paradas por código en otra pista y por pista desconocida
  se comportan como se diseñaron. Un paquete desconocido responde 404.
- Un borrador confirmado en una pista de prueba aparece al leerla de nuevo, y la verificación pasa.
- Una versión `completed` enviada a la pista de producción aparece al leerla de nuevo mientras está
  en revisión; la verificación pasa y la repetición responde sin cambios.
- Subir de nuevo un paquete idéntico no da error, y asignar un código menor a una pista tampoco
  (secciones 5 y 6).

## Fuentes

Consultadas el 2026-12-27:

- Ediciones: <https://developers.google.com/android-publisher/edits>
- Pistas: <https://developers.google.com/android-publisher/tracks>
- Subida de archivos: <https://developers.google.com/android-publisher/upload>
- `edits.bundles.upload`: <https://developers.google.com/android-publisher/api-ref/rest/v3/edits.bundles/upload>
- `edits.bundles`: <https://developers.google.com/android-publisher/api-ref/rest/v3/edits.bundles>
- `edits.bundles.list`: <https://developers.google.com/android-publisher/api-ref/rest/v3/edits.bundles/list>
- `edits.tracks`: <https://developers.google.com/android-publisher/api-ref/rest/v3/edits.tracks>
- `edits.commit`: <https://developers.google.com/android-publisher/api-ref/rest/v3/edits/commit>
- `applications.tracks.releases`: <https://developers.google.com/android-publisher/api-ref/rest/v3/applications.tracks.releases>
- Cuenta de servicio y permisos: <https://developers.google.com/android-publisher/getting_started>
  y <https://support.google.com/googleplay/android-developer/answer/9844686>
- Límite de las notas (500 caracteres Unicode por idioma): <https://support.google.com/googleplay/android-developer/answer/9859348>
- Publicación administrada: <https://support.google.com/googleplay/android-developer/answer/9859654>
- Documento de descubrimiento v3 (revisión 20261216), en la copia del cliente oficial de Go:
  <https://github.com/googleapis/google-api-go-client/blob/main/androidpublisher/v3/androidpublisher-api.json>

## Consecuencias

- La misma orden publica a mano y en CI, y su salida registra paquete, SHA-256, pista y notas.
- Repetir `-Apply` con la misma versión no sube nada.
- No hay camino de vuelta desde el cmdlet: no publica un código menor que el de la pista. Corregir es publicar una versión nueva o detener la actual en Play Console.
- Fuera de alcance: compilar y firmar, mapping y símbolos nativos, lanzamientos graduales, promoción
  entre pistas, ficha de la tienda y `Publish-AppApple`.
