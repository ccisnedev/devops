# Changelog
All notable changes to this project will be documented in this file.

The format loosely follows [Keep a Changelog](https://keepachangelog.com/)
and the project adheres to [Semantic Versioning](https://semver.org/).

Después de 10.9.2, las entradas las genera Release Please a partir de los títulos de las PR
(Conventional Commits, en inglés), y la versión la sube su PR de release (ADR 0030). Las entradas
de 10.9.2 y anteriores se escribieron a mano y quedan como estaban.

## [11.1.1](https://github.com/ccisnedev/devops/compare/macss-devops-v11.1.0...macss-devops-v11.1.1) (2027-01-01)


### Bug Fixes

* **nodeapi:** build in a shallow git clone of HEAD so build scripts that call git keep working ([#227](https://github.com/ccisnedev/devops/issues/227)) ([d1a2b2e](https://github.com/ccisnedev/devops/commit/d1a2b2e43cb982a4c4bc97ffa42d86b670a0023f))

## [11.1.0](https://github.com/ccisnedev/devops/compare/macss-devops-v11.0.1...macss-devops-v11.1.0) (2026-12-31)


### Features

* **nodeapi:** deploy APIs managed with pnpm ([#223](https://github.com/ccisnedev/devops/issues/223)) ([79bc0b4](https://github.com/ccisnedev/devops/commit/79bc0b48ff2991a9809c39587e86a19eee4cd05c)), refs [#191](https://github.com/ccisnedev/devops/issues/191)

## [11.0.1](https://github.com/ccisnedev/devops/compare/macss-devops-v11.0.0...macss-devops-v11.0.1) (2026-12-31)


### Bug Fixes

* **pgschema:** copy the target's extensions to the plan database ([#219](https://github.com/ccisnedev/devops/issues/219)) ([df183da](https://github.com/ccisnedev/devops/commit/df183daba9dcb272ca66ec5455f0a58c37165475))

## [11.0.0](https://github.com/ccisnedev/devops/compare/macss-devops-v10.10.0...macss-devops-v11.0.0) (2026-12-30)


### ⚠ BREAKING CHANGES

* **nodeapi:** with processManager pm2, a hand-written ecosystem.config.json/.cjs/.js whose apps do not declare an absolute cwd equal to or inside /opt/app/<app>/current, or whose script resolves inside releases/, no longer deploys, and a generated ecosystem whose process declares an absolute cwd outside current is rejected. A rollback to such a release is blocked in the plan. Fix: add cwd: '/opt/app/<app>/current' to every app (with a relative script), or declare runtime.processes in publish.yaml and let the module generate ecosystem.config.json. See docs/migracion-11.0.0.md.

### Features

* **publish:** prune old releases with releases.keep ([#218](https://github.com/ccisnedev/devops/issues/218)) ([0089299](https://github.com/ccisnedev/devops/commit/00892990cc67506ae4adf5bd4d5317036e2c62cf))


### Bug Fixes

* **nodeapi:** build in a temporary Linux copy of the commit, never in the project folder ([#194](https://github.com/ccisnedev/devops/issues/194)) ([782b60b](https://github.com/ccisnedev/devops/commit/782b60be04ed7cf18d4369fd93a9442ee4b258a5))
* **nodeapi:** refuse to deploy a pm2 ecosystem whose apps do not declare cwd in current ([#216](https://github.com/ccisnedev/devops/issues/216)) ([034190c](https://github.com/ccisnedev/devops/commit/034190cec24714b222064fd553227844eb21fce1)), refs [#148](https://github.com/ccisnedev/devops/issues/148)
* **pm2:** check that bash can load the env file before uploading it or deleting the process ([#215](https://github.com/ccisnedev/devops/issues/215)) ([e150ea4](https://github.com/ccisnedev/devops/commit/e150ea46164efa3ffd46bc884dabd059d9dcdb7c))

## [10.10.0](https://github.com/ccisnedev/devops/compare/macss-devops-v10.9.2...macss-devops-v10.10.0) (2026-12-30)


### Features

* **powershell:** add -AppBundle to Invoke-FlutterBuild ([#196](https://github.com/ccisnedev/devops/issues/196)) ([22538d5](https://github.com/ccisnedev/devops/commit/22538d55bb20b1222b44364774de2f6fd602d51f)), refs [#195](https://github.com/ccisnedev/devops/issues/195)

## [10.9.2] - 2026-12-29

### Fixed

- Windows PowerShell 5.1 no podía leer `CloudRunHelpers.ps1`, que usaba el operador `??` de PowerShell 7, ni `DeployPlan.ps1` y `Publish-NodeApi.ps1`, que tienen acentos y no llevaban BOM: con la página de códigos 1252 se leían mal y daban errores de sintaxis. Una prueba analiza con `powershell.exe` los archivos que el módulo carga (#164).

## [10.9.1] - 2026-12-29

### Fixed

- `Invoke-PgSchema -Apply:$false` desplegaba. Ahora el valor de `-Apply` decide el modo y se comporta como `-Plan`, también con `-Bootstrap` (ensaya el script de inicialización y lo deshace) (#163).

## [10.9.0] - 2026-12-28

### Added

- `Invoke-DartBuild`: compila un CLI Dart a un ejecutable de un solo archivo con `dart compile exe`, un binario por ambiente (ADR 0029). Con `-EnvFile`, cada clave salvo las `MACSS_*` llega como `-DCLAVE=valor` (`String.fromEnvironment`), con la regla de `Invoke-FlutterBuild`: aviso para las claves con nombre de secreto y, si el proyecto tiene `.env.example`, error antes de compilar si falta una clave o está vacía. El nombre del binario sale de la clave que termina en `BINARY_NAME` (`MA_BINARY_NAME=ma-uat` → `release/ma-uat.exe`), de `-Name` o del `name` del pubspec; `.exe` solo si el destino es Windows. Rechaza un valor con coma, que `dart compile exe` partiría sin error. `-Target`, `-OutputDir`, y `-TargetOs` / `-TargetArch` para compilar hacia Linux. Verifica que el binario sea un PE o un ELF según el destino. No usa `dart build cli`: en Dart 3.11 está en preview, no acepta `-D`, no deja elegir el nombre ni compilar para otro sistema y produce una carpeta `bundle/`.

### Changed

- La función privada que compila las APIs de `Publish-DartApi` pasa de `Invoke-DartBuild` a `Invoke-DartApiCompile`, para no reemplazar al cmdlet nuevo. `Publish-DartApi` no cambia.

## [10.8.0] - 2026-12-28

### Added

- `Publish-NodeApi -ShowReleases` y `-RollbackTo <previous|release>`, con los mismos comandos y reglas que en `Publish-StaticWeb` (ADR 0026, ADR 0027). Un release está completo si tiene un `RELEASE` que lo declara y el `runtime.entrypoint`. El plan dice qué vuelve (el código, su `.env` y su `ecosystem.config.json`) y qué no (la base de datos, `shared/` y la versión de Node del servidor), de dónde sale el `.env` de cada release según a dónde resuelve (un archivo o un enlace dentro del propio release, `shared/.env`, o un enlace a otro sitio, que se avisa con su ruta aunque los dos releases enlacen al mismo archivo), las claves del `.env` que solo tiene cada release (solo nombres, nunca valores) y el `PORT` de cada uno; un cambio de puerto es un aviso, porque nginx sigue apuntando al actual. Bloquea si el destino no declara `PORT`, y el servidor lo vuelve a exigir, con el mismo valor que vio el plan, antes de mover `current`. Con `-Apply` mueve `current`, reinicia por el mismo camino que el despliegue (`pm2 delete` + `start` + `save`, o `systemctl restart`) y verifica con el mismo healthcheck del despliegue, en el puerto del destino. Con `health.releaseField` en `publish.yaml`, la respuesta tiene que decir el release destino, y eso prueba que la respuesta del healthcheck la generó su código (ADR 0027 §6). En los dos casos, un sondeo de los procesos detecta las fallas operativas comunes: un proceso que no se reinició o corre desde otro release (su directorio de trabajo o su script), uno que arranca con código en línea (`--eval`, `-e`, `--print`, `-p`, `-pe`, `--run`, `-i`, el script `-`, también con `_` por `-`) y un puerto que atiende otro proceso; el error nombra el proceso, la opción o el pid que escucha. Los procesos de pm2 de la app se eligen por sus rutas resueltas y por los nombres que declara el ecosystem, así que un alias fuera de la carpeta de la app no los esconde. El sondeo de procesos solo cuenta si llegó completo: un código distinto de 0, ssh que no conecta o se corta, o una salida sin su marca de fin (`PROBE:end`) es un fallo, no una lista que se interpreta. Si no verifica, vuelve al release en que estaba, lo reinicia y lo verifica; si eso también falla, dice en qué estado quedó y da los comandos manuales.
- `health.releaseField` en `publish.yaml` de `Publish-NodeApi` (opcional): el nombre de un campo del JSON del healthcheck que dice qué release responde. La app lo lee del `RELEASE` junto a su propio código (`__dirname`, `import.meta.url`), nunca del directorio de trabajo ni del entorno. Con la clave, el despliegue exige que responda el release nuevo, el rollback el destino y la vuelta automática el de origen; un valor distinto, un campo que falta o una respuesta que no es un objeto JSON es un fallo, y el error dice el esperado y el recibido. Sin la clave todo sigue igual, pero los dos planes y el resumen del despliegue lo avisan en la fila `Identidad`: la verificación solo detecta fallas operativas comunes y no prueba qué código responde. Un valor que no es un nombre de campo simple es un error claro. Con la clave, un release desplegado antes de que la app expusiera el campo no sirve de destino (responde sin él, y el rollback falla y vuelve); para volver a uno de esos, se quita la clave para ese rollback y se acepta el aviso.

### Changed

- `Publish-NodeApi -Apply` y `Publish-DartApi -Apply` (que comparten `Install-NodeApi.sh`) toman el bloqueo `flock` de la app, mueven `current` en un solo paso, se niegan si `current` existe y no es un symlink y agregan la línea `deploy` a `<app>/.macss/history`. Con `useSudo: true`, `.macss` se crea con sudo y queda del usuario de despliegue. Requiere `flock` (util-linux) en el servidor.
- El listado y el cambio de `current` son los mismos scripts para todos los tipos de app (`List-Releases.sh`, `Switch-Release.sh`) y el flujo de plan, confirmación, cambio, verificación y vuelta es una sola función (`Invoke-ReleaseCommand`). Lo propio de cada tipo es un chequeo que se antepone al script (`ReleaseCheck-StaticWeb.sh`, `ReleaseCheck-NodeApi.sh`). `Publish-StaticWeb` no cambia, salvo dos textos que ya no hablan de "el sitio".
- El healthcheck de `Publish-NodeApi` (despliegue y rollback) y de `Publish-DartApi` exige un código 2xx y no sigue redirecciones: antes un 3xx pasaba, porque curl no lo toma por error. Un 3xx, 4xx o 5xx es un intento fallido que se reintenta, y el mensaje dice el código recibido.

### Fixed

- El healthcheck de `Publish-NodeApi` (despliegue y rollback) y de `Publish-DartApi` no tenía tiempo límite: una app que aceptaba la conexión y no respondía lo dejaba esperando sin fin, y un rollback quedaba con `current` en el destino, sin verificar y sin vuelta automática. Cada intento tiene ahora un tope de 10 s (5 s para conectar); el intento cortado cuenta como fallido y se reintenta con `health.retries` y `health.interval`.
- El healthcheck pasaba por el proxy del usuario de despliegue (`http_proxy`, `ALL_PROXY`) y lo podía responder el proxy en lugar de la app. Ahora va directo a `127.0.0.1`.
- `-ShowReleases` y `-RollbackTo` (`Publish-StaticWeb`, `Publish-NodeApi`): los comandos que sugieren el listado, el plan y el mensaje final escriben `-EnvFile` y `-RollbackTo` entre comillas simples cuando tienen espacios o caracteres especiales; antes no se podían copiar y pegar.
- `-RollbackTo -Apply`: si `current` cambió desde el plan, el error dice a qué release apunta ahora según el servidor; antes repetía el que había visto el plan. Lo mismo si otra operación lo mueve antes de la vuelta automática, o si la vuelta no puede moverlo porque el release de origen ya no está completo u otra operación tiene el bloqueo: antes decía que `current` "puede estar" en el destino. `Switch-Release.sh` dice a qué apunta `current` en toda salida con error, o que no existe o no se pudo leer, sin necesitar el bloqueo.
- `-RollbackTo -Apply`: los comandos manuales que da el error (el symlink y, en `Publish-NodeApi`, el reinicio) citan cada ruta para bash y el comando remoto para PowerShell, sin escribir nunca una comilla doble: un valor que la tiene va a bash como `$'...'` con `\x22`. Se pegan igual en pwsh 7 y en Windows PowerShell 5.1, que no escapa las comillas dobles al pasarle el argumento a `ssh.exe`. Con un espacio, una comilla, `$`, un acento grave o `;` en el nombre del release o en la ruta del ecosystem no se podían pegar.
- `Publish-NodeApi -Apply` leía `health.retries` y `health.interval` de `publish.yaml` pero no los pasaba al healthcheck, que usaba siempre 6 intentos cada 2 segundos.
- `Publish-NodeApi -Apply` nombraba la ruta remota `current/.env` en lugar del env file local en el mensaje "subido como .env" y en los mensajes del puerto con `.env` compartido: una variable local con el mismo nombre (sin distinguir mayúsculas) pisaba `-EnvFile`.

## [10.7.1] - 2026-12-28

### Fixed

- `New-SshAccess` y `Remove-SshAccess`: el dueño de `authorized_keys` se asigna con el uid y el gid primario del usuario (`id -u`, `id -g`), no con `usuario:usuario`. En cuentas cuyo grupo primario no se llama como el usuario, como las de un servicio de directorio, `chown` fallaba con `invalid group` después de instalar la llave: `New-SshAccess` terminaba con error sin registrar el alias ni verificar el ingreso, aunque la llave ya servía. Volver a ejecutar el mismo comando con `-BootstrapIdentityFile <llave>` completa el alta sin pedir contraseña.

## [10.7.0] - 2026-12-27

### Added

- `Publish-AppGoogle`: publica un Android App Bundle ya compilado y firmado en una pista de Google Play, con el contrato `-Plan` / `-Apply` / `-EnvFile` / `-AutoApprove` y `-Bundle <ruta.aab>` (ADR 0028, #175). El env file da `DEPLOY_SERVICE_ACCOUNT`, `PLAY_PACKAGE_NAME`, `PLAY_TRACK` (sin valor por omisión) y, opcionales, `PLAY_RELEASE_STATUS` (`completed` o `draft`) y `PLAY_RELEASE_NOTES_DIR` (un `<idioma>.txt` por idioma, máximo 500 caracteres). `-Plan` muestra la versión de `pubspec.yaml`, el paquete con su SHA-256, el contenido de las pistas y las notas. `-Apply` usa una sola edición de la Google Play Developer API: sube el paquete de forma reanudable, exige que el código de versión y el SHA-256 que informa Google sean los locales, asigna la pista con el nombre de versión `37 (1.4.2)`, como los que se crean a mano en Play Console, confirma y la lee de nuevo; un fallo antes de confirmar descarta la edición. Si la pista ya tiene la versión, termina sin subir; si está en otra, se detiene, y también si la pista de destino ya tiene un código mayor, porque Google aceptaría reemplazarla por una versión anterior. El plan dice si Google Play ya tiene un paquete con ese código. No cancela una revisión en curso. La identidad es la cuenta de despliegue suplantada con gcloud, sin claves. Solo necesita gcloud.

## [10.5.0] - 2026-12-24

### Added

- `Publish-StaticWeb -ShowReleases`: lista los releases del servidor con su fecha de despliegue, tamaño y si están completos; marca `current` y `previous` y termina con los comandos de rollback con el mismo `-EnvFile` (ADR 0026). Solo lee.
- `Publish-StaticWeb -RollbackTo <previous|release>`: vuelve a un release que ya está en el servidor, sin compilar ni subir nada. Sin `-Apply` solo muestra el plan. Con `-Apply` valida el destino antes de tocar `current`, exige que `current` siga siendo el del plan, lo mueve en un solo paso, verifica lo que sirve nginx y, si no verifica, vuelve solo al release en que estaba.
- Historial en el servidor (`<app>/.macss/history`): cada despliegue y cada rollback registran fecha, acción, release de origen y destino, y `usuario@equipo` de quien lo ejecutó. `previous` es el release del que se salió en el último cambio: repetir `-RollbackTo previous` deshace el rollback.

### Changed

- El despliegue y el rollback de `Publish-StaticWeb` toman un bloqueo (`flock` sobre `<app>/.macss/lock`): una segunda operación sobre la misma app falla en el acto. Requiere `flock` (util-linux) en el servidor.

## [10.4.0] - 2026-12-23

### Added

- `Invoke-OraSchema`: despliegue declarativo de un esquema de Oracle, desde 11.2, con `-Init` / `-Plan` / `-Apply` / `-Schema` / `-EnvFile` / `-AutoApprove` (ADR 0025). El repositorio tiene un objeto por archivo (tablas, índices, llaves foráneas, comentarios, secuencias, vistas, sinónimos privados, paquetes, procedimientos, funciones, triggers y tipos); el cmdlet lo compara con el diccionario del servidor y muestra el plan con el SQL de cada paso. Reemplaza el código y las vistas que difieren, crea lo que falta y genera `ALTER TABLE` para columnas y constraints. Borra lo que está en el servidor y no en el repositorio (como `DropObjectsNotInSource` de sqlpackage; con `drop_objects_not_in_source: false` solo lo informa) y recrea el índice, el constraint o la llave foránea cuya definición cambió. Se detiene, sin aplicar nada, si el plan borra una tabla con filas o una columna con valores (como `BlockOnPossibleDataLoss`; se desactiva con `block_on_data_loss: false`). Los borrados van sin `PURGE` ni `CASCADE`: la tabla borrada queda en la papelera de Oracle. Una llave primaria referenciada que cambia se lista como diferencia manual e impide aplicar. Tras aplicar recompila y falla si un objeto que era válido quedó inválido, si uno que el plan creó o reemplazó no quedó válido, o si un plan nuevo no sale vacío. La comparación es propia: no usa `DBMS_METADATA_DIFF`, cuyo uso exige la licencia del Change Management Pack. Requiere PowerShell 7.4; el driver (`Oracle.ManagedDataAccess.Core`) se descarga la primera vez y se verifica por hash, o se toma de `MACSS_ORACLE_DRIVER`. No necesita cliente de Oracle.

## [10.3.1] - 2026-12-22

### Fixed

- El plan de `Publish-StaticWeb` y `Publish-FlutterWeb` buscaba el `root` y el `listen` del site de nginx solo en el archivo del site. Un `root` dentro de un snippet incluido (`include snippets/<app>.conf;`) se informaba como "el site no sirve desde .../current", un bloqueante falso. Ahora el sondeo lee también los archivos que el site incluye (un nivel, con rutas relativas a `/etc/nginx` y globs).
- `listen 127.0.0.1:3102` se leía como el puerto 127. Ahora se toma el número final, también en `[::]:3102`.

## [10.3.0] - 2026-12-22

### Added

- `New-DeployUser`: crea en un servidor la cuenta de despliegue a través del alias del administrador, con `-Plan` / `-Apply` / `-AutoApprove` / `-User` / `-SshConfigPath` / `-KeyPath` (ADR 0024). La cuenta se llama `deploy` salvo `-User`, no tiene clave ni sudo y no puede estar en `sudo`, `wheel`, `admin` ni `docker`; una cuenta existente con esos derechos es un bloqueante con el comando para quitarlos. Genera la llave `~/.ssh/<vm>-<usuario>`, la autoriza en el servidor en la misma conexión que crea la cuenta, agrega el alias `<vm>-<usuario>` y verifica como la cuenta nueva que entra y que sudo se niega. Es idempotente.
- README: convención de alias `<vm>-<usuario>` y del usuario de despliegue.

## [10.2.0] - 2026-12-22

### Added

- `Publish-StaticWeb`: publica un sitio estático de cualquier framework (export de Next.js, Vite, Astro, Flutter Web) en un servidor Linux con nginx, con `-Init` / `-Plan` / `-Apply` / `-EnvFile` / `-AutoApprove` / `-Force` / `-AllowDirty` (ADR 0023). Ejecuta el `build.command` de `publish.yaml` en un `pwsh` hijo, con las variables del env file sin las `MACSS_*`, y publica `build.output`. `name` y `version` salen de `package.json` o de `pubspec.yaml`; `publish.yaml` puede fijar `name`. Cada release es `v{versión}+{commit}`; un árbol con cambios sin commitear falla salvo `-AllowDirty`. Escribe `macss-release.json` en el sitio, instala en `/var/www/<name>/releases/<release>` verificando antes el artefacto, mueve `current` de forma atómica y comprueba que el puerto sirve ese release. Si el site de nginx no existe lo crea con `routing: spa` (todo a `index.html`) o `routing: files` (`/casos` → `casos.html`, lo demás 404). Publicar no usa sudo: la carpeta `/var/www/<name>` debe ser del usuario de despliegue y los archivos quedan suyos con 644/755. El plan comprueba esos permisos y si hay sudo para crear un site nuevo, y si falta la preparación única la marca como bloqueante con los comandos que debe ejecutar un administrador.
- `Resolve-ReleaseIdentity`: el criterio del release con commit y del árbol sucio, compartido por `Publish-DartApi` y `Publish-StaticWeb`.

### Changed

- `Configure-NginxSite.sh` acepta `__ROUTING__` y `__CMDLET__` opcionales; sin ellos genera el mismo site de SPA que antes.
- El sondeo del plan de `Publish-FlutterWeb` informa además el usuario de despliegue, si puede escribir en la carpeta del sitio y si tiene sudo; `Publish-FlutterWeb` todavía no lo usa.
- `Invoke-WebVerification` acepta `-VersionPath` (default `version.json`) y `-ExpectedRelease`, que exige el release completo y no solo la versión. Sin ellos, el comportamiento de `Publish-FlutterWeb` no cambia.

## [10.1.0] - 2026-12-21

### Added

- `Publish-DartApi`: despliega una API Dart (shelf) a un servidor Linux por SSH con el contrato `-Init` / `-Plan` / `-Apply` / `-EnvFile` / `-AutoApprove` / `-AllowDirty` / `-PushShared` de `Publish-NodeApi`: releases versionados con symlink `current`, pm2 (por omisión) o systemd, y healthcheck en `{api.basePath}/health` con `health.retries` y `health.interval`. En vez de empaquetar fuentes compila en local un binario nativo con `dart pub get` y `dart compile exe --target-os=linux --target-arch=x64 -DAPP_VERSION=<versión>`, también desde Windows y macOS (requiere Dart 3.8 o superior, que se comprueba antes de compilar), en el sitio para que funcionen las dependencias por ruta. El servidor no necesita el SDK de Dart. `name` y `version` salen de `pubspec.yaml`; `publish.yaml` admite `name:` para fijar el nombre del servicio en minúsculas. El tar.gz lleva `bin/server` y el env file como `.env` (sin `MACSS_DEPLOY_*`), salvo que `.env` sea un `runtime.sharedPaths` (ADR 0014). pm2 arranca el binario sin intérprete y con el directorio de trabajo en `current`, porque la app lee su `.env` de ahí; systemd lo ejecuta directo. Un árbol con cambios sin commitear falla salvo `-AllowDirty`, que marca la release con `-dirty` (ADR 0022).

### Changed

- `Manage-NodeProcess.sh`, `Install-NodeApi.sh` y `Healthcheck.sh` aceptan placeholders opcionales (`__INTERPRETER__`, `__EXECUTABLE__`, `__ENV_IN_TARBALL__`, `__CMDLET__`, `__RETRIES__`, `__INTERVAL__`) para servir también a `Publish-DartApi`; sin ellos el comportamiento de `Publish-NodeApi` no cambia.

## [10.0.0] - 2026-12-15

### Changed (breaking)

- `Get-RepoInfo`, `Test-RepoHealth` y `New-DeployWorkflow`: `-Org` es obligatorio. Ya no hay una organización de GitHub por omisión. `New-DeployWorkflow` busca las plantillas en `~/Code/<Org>/.github/templates/workflows`, además de `-TemplatePath` y `$env:PSDEVOPS_TEMPLATES`.

### Changed

- Documentación, ejemplos y pruebas usan nombres, dominios y direcciones genéricos (rangos de documentación como `192.0.2.0/24`) en lugar de datos de proyectos reales.

## [9.1.0] - 2026-12-15

### Added

- `Publish-FirebaseHosting`: compila una web Flutter y la publica en un sitio de Firebase Hosting con el contrato `-Plan` / `-Apply` / `-EnvFile` / `-AutoApprove` / `-AllowDirty` de `Publish-CloudRun`. El env file da `GCP_PROJECT`, `FIREBASE_HOSTING_TARGET` y, opcional, `DEPLOY_SERVICE_ACCOUNT`; el resto son dart-defines (ADR 0018). `-Plan` lee la versión y el commit publicados en el canal `live` sin compilar; `-Apply` publica solo `--only hosting:<target>` y verifica el sitio. La CLI de Firebase se autentica con Application Default Credentials, sin `firebase login` ni `FIREBASE_TOKEN` (ADR 0021, #144).

## [9.0.2] - 2026-12-14

### Fixed

- `Publish-CloudRun -AllowDirty`: el nombre de la revisión incluye una huella de lo que no está en commit. Antes, un segundo cambio sin commit daba el mismo nombre y el cmdlet respondía "Sin cambios" sin construir ni desplegar (#122).
- `Publish-CloudRun -Apply`: conserva las etiquetas de tráfico que no son suyas (`beta`, `qa`, etc.). Antes las eliminaba al crear la revisión candidata, y con ellas sus URLs (#124).

## [9.0.1] - 2026-12-14

### Fixed

- `Invoke-PgSchema`: `PGSSLMODE` del env file vuelve a respetarse en la conexión directa (psql, pg_dump y pgschema). Desde la 8.0.0 se usaba siempre `prefer`. `verify-ca` y `verify-full` necesitan `PGSSLROOTCERT`, que el cmdlet lleva a sus contenedores (#123).
- `Invoke-PgSchema`: el plan de un esquema que usa una columna que otro esquema agrega en el mismo despliegue se difiere, igual que cuando falta el objeto. Antes fallaba y obligaba a desplegar en dos pasos (#134).

## [9.0.0] - 2026-12-14

### Changed (breaking)

- `Invoke-PgSchema -Bootstrap` ya no aplica por sí solo: modifica a `-Plan` y a `-Apply`. `-Bootstrap -Plan` ensaya el script de inicialización (lo ejecuta, muestra cada sentencia y lo deshace) y `-Bootstrap -Apply` lo aplica. `-Bootstrap` solo falla indicando las dos formas (#125).
- `Invoke-PgSchema -Bootstrap`: el script corre en una sola transacción que abre el cmdlet. Un script con `BEGIN`, `COMMIT`, `ROLLBACK` o `\connect` propios se rechaza antes de conectar.
- `Invoke-PgSchema` sin modo ejecuta `-Plan`, que ya estaba documentado como modo por omisión; antes pedía el parámetro.

### Fixed

- `Invoke-PgSchema -Bootstrap`: los valores de `init_vars` (contraseñas en DEV) ya no van en la línea de órdenes de `docker` y `psql`: viajan por el entorno y el script los recibe con `\getenv`. `init.sql` no cambia. Requiere psql 15 o superior en `plan_image` (#120).
- `Invoke-PgSchema -Bootstrap -Apply` toma el candado de despliegue.

## [8.1.5] - 2026-12-14

### Fixed

- `Invoke-PgSchema`: un cambio de tipo sobre una columna usada por una vista hacía fallar `-Apply` a mitad, con los esquemas anteriores ya aplicados. Ahora `-Plan` lo avisa con la columna y las vistas que la usan, y `-Apply` se detiene antes de aplicar ningún esquema (#132).

## [8.1.4] - 2026-12-14

### Fixed

- `Invoke-PgSchema`: la copia a la base de planificación se limita a los esquemas de `pgschema.yaml`. Desde 8.1.2 copiaba toda la base y el despliegue fallaba si no podía leer un esquema ajeno (#133).
- `Invoke-PgSchema`: si la copia falla, avisa con la causa real y sigue (primero solo con los esquemas propios, después con la base de planificación vacía) en lugar de abortar culpando a `plan_image`.
- `Invoke-PgSchema`: cualquier fallo al levantar la sesión (token de Cloud SQL, proxy, base de planificación) limpia los contenedores, la red y los temporales que ya había creado (#121).

### Added

- `pgschema.yaml`: `plan_seed_schemas`, lista opcional de esquemas no administrados cuya estructura se copia a la base de planificación.

## [8.1.3] - 2026-12-14

### Fixed

- `Invoke-PgSchema -Apply`: aplica exactamente el plan que mostró. Cada plan se guarda en JSON con la huella del esquema y `apply` ejecuta ese archivo en lugar de volver a planificar; si el esquema cambió entre el plan y su aplicación, pgschema lo rechaza y el cmdlet lo informa sin tocar ese esquema (#119).
- `Invoke-PgSchema -Apply`: un esquema diferido muestra su plan, lista sus pasos de riesgo y pide confirmación antes de aplicarse (con `-AutoApprove` sigue sin preguntar). Antes se aplicaba sin mostrar nada (#118).
- `Invoke-PgSchema`: el reintento por fallo al abrir la conexión ya no puede repetir un `apply` sobre un esquema que cambió: lo impide la huella del plan guardado.

## [8.1.2] - 2026-12-10

### Fixed

- `Invoke-PgSchema`: un esquema con vistas o funciones SQL que leen objetos de otro esquema fallaba al planificar con "relation ... does not exist", porque la base de planificación estaba vacía. Ahora parte con la estructura del destino (sin datos, dueños ni permisos) y se actualiza después de aplicar cada esquema.
- `Invoke-PgSchema`: el plan diferido cubre también ese caso cuando el objeto lo crea un esquema anterior del mismo despliegue.

## [8.1.1] - 2026-12-10

### Fixed

- `Publish-CloudRun`: la verificación leía mal el cuerpo cuando el servicio responde con un tipo de contenido que no es de texto conocido (`application/health+json`) y fallaba con "responde la versión ''" aunque la revisión estuviera sana.
- `Publish-CloudRun`: cuando la verificación recibe un código distinto de 2xx, el mensaje incluye el inicio del cuerpo.
- `Publish-CloudRun -Plan`: termina con `$LASTEXITCODE` en 0 cuando el plan se generó (#129).

## [8.1.0] - 2026-12-10

### Added

- `Publish-CloudRun`: `version_pattern` en `cloudrun.yaml`. Lee la versión de cualquier archivo de texto con una expresión regular de un grupo de captura, para servicios cuya versión es una constante del código y no la del paquete.

## [8.0.1] - 2026-12-10

### Fixed

- `Invoke-PgSchema`: si pgschema no logra abrir la conexión con el destino (red inestable o un
  túnel que reinicia la conexión), la orden se repite hasta cuatro veces antes de fallar. Antes,
  un solo corte en cualquiera de los esquemas abortaba el plan o el despliegue completo.

## [8.0.0] - 2026-12-10

### Added

- **`Publish-CloudRun`: despliegue de un servicio de Cloud Run** con `-Plan`, `-Apply` y
  `-Rollback`. El servicio se declara en un YAML versionado (`deploy/service.yaml`) y el env file
  aporta los valores del ambiente. `-Apply` construye la imagen, la sube y la cita por digest, crea
  la revisión sin tráfico con la etiqueta `candidata`, la verifica con las rutas de
  `cloudrun.yaml` y solo entonces le da tráfico (`-Traffic`, 100 por omisión). La revisión que
  atendía queda con la etiqueta `anterior`, que es a la que vuelve `-Rollback`. Si la candidata no
  verifica, queda con 0 % y el servicio sigue como estaba. Ver ADR 0020.
- **`Invoke-PgSchema`: destino Cloud SQL.** Si el env file declara `CLOUDSQL_INSTANCE` y
  `DEPLOY_SERVICE_ACCOUNT`, el cmdlet abre el Cloud SQL Auth Proxy con un token de esa cuenta
  (suplantada por quien ejecuta, persona o CI) y entra con autenticación IAM, sin contraseña.
- **`Invoke-PgSchema -Bootstrap`:** ejecuta el `init.sql` del proyecto (roles, esquemas, permisos de
  esquema: lo que pgschema no gestiona) con el administrador de la instancia.
- **`Invoke-PgSchema`: un despliegue a la vez por base** (candado consultivo), verificación
  posterior (replan sin cambios, sin índices inválidos, todo a nombre de `owner_role`) y lista de
  los pasos del plan que pueden perder datos o acceso. La lista informa y no frena: el control es
  la revisión del plan real.

### Changed

- **BREAKING: `Invoke-PgSchema -Init` genera los archivos del proyecto** (`pgschema.yaml`,
  `pgschema.toml`, `init.sql`, `.env.example`) y ya no escribe un `.env`. `Publish-CloudRun -Init`
  hace lo propio con `cloudrun.yaml`, `deploy/service.yaml` y `.env.example` (ADR 0002).
- **BREAKING: `Invoke-PgSchema` se reescribió para pgschema 2.x y corre todo en contenedores.**
  pgschema, la base de planificación y el proxy se levantan en una red efímera por invocación; la
  imagen de pgschema se fija por digest en `pgschema.yaml`. Requiere Docker (y `gcloud` para
  Cloud SQL); ya no usa WSL ni un pgschema instalado. El proyecto declara en `pgschema.yaml` la
  base (`database`), los esquemas en orden de dependencia, `owner_role` e `init`. El env file dice
  solo a qué instancia se apunta. Un esquema que referencia tablas de otro que todavía no está
  aplicado se planifica al llegar su turno (plan diferido). Ver ADR 0019.

### Removed

- **BREAKING: `Invoke-PgSchema -Dump` y `-Script`**, y las claves `PGSCHEMA_PLAN_*` del env file
  (la base de planificación ya no es del proyecto). Se borran sin andamiaje porque no quedan
  llamadores (ADR 0012).

## [7.2.0] - 2026-11-29

### Added

- **`New-FlutterFlavorAssets`: ícono adaptativo por flavor.** Si la app tiene
  `android/app/src/main/res/mipmap-anydpi-v26/<ícono>.xml` (el que muestra Android 8+), cada
  ambiente recibe su propio `<ícono>.xml`: el de main con la etiqueta como una capa más del
  foreground, en `drawable-*/<ícono>_etiqueta.png` (108dp, transparente). Antes solo generaba el
  ícono clásico y avisaba: en Android 8+ el launcher mostraba el ícono de main, sin etiqueta, y
  DEV, UAT y prod se veían iguales (pasó en sitio_b). El fondo, el foreground y el monochrome de
  main no cambian. Acepta `<foreground android:drawable="..."/>` y un drawable anidado (el
  `<inset>` de flutter_launcher_icons).

### Changed

- **`MACSS_FLUTTER_FLAVOR` llega a la app como dart-define** (`Invoke-FlutterBuild` y
  `Publish-FlutterWeb`, en todas las plataformas). Es el ambiente: la app lo lee para la cinta y
  el guard, y ya no necesita una clave propia con el mismo valor (`AMBIENTE`). Es la única
  `MACSS_*` que entra al binario. Si el `.env.example` la declara, el contrato la exige con valor.
  ADR 0018 §9.

## [7.1.0] - 2026-11-28

### Added

- **`New-FlutterFlavorAssets`: el ícono, el nombre y la lista de ambientes de cada flavor salen de
  `flavors.json`.** Una app Flutter con flavors (dev, uat, demo...) necesita, por cada uno, el
  ícono en 5 tamaños, el nombre visible y, del lado de Dart, la lista de ambientes válidos. Hecho a
  mano son 7 archivos por ambiente y por app. Con el cmdlet, agregar un ambiente es una línea:

  ```json
  { "nombre": "Portal", "icono": "assets/icon/icon.png",
    "flavors": { "uat": { "etiqueta": "UAT", "color": "#FFB300" } } }
  ```

  - Ícono: el de prod con una etiqueta del color y texto del ambiente, **centrada abajo**. En una
    esquina la recortaba la máscara del launcher (Samsung redondea las esquinas, Pixel lo hace
    círculo): se leía "DEMC" y "CIRIOŃ" en un Samsung real.
  - Nombre: `android/app/src/<ambiente>/res/values/strings.xml` con "<nombre> <etiqueta>".
  - Dart: `lib/app/ambientes.g.dart` (o la clave `dart`) con `ambientesValidos` y el color de la
    cinta de cada ambiente.
  - Valida el json antes de escribir nada: nombres en minúsculas y dígitos (son sufijo del
    applicationId), `prod` fuera de la lista, colores `#RRGGBB`.
  - Avisa si la app tiene ícono adaptativo (solo genera el clásico) o carpetas de ambientes que ya
    no están en el json.
  - Solo Windows (System.Drawing). Lo generado se versiona: compilar no depende del cmdlet.

### Fixed

- **`Invoke-FlutterBuild -Web` / `-Windows` dejaba el build anterior donde se esperaba el nuevo.**
  Move-Item sobre una carpeta destino que ya existe no la reemplaza: mete el build nuevo dentro
  (`release/app_x_v1.36.0_web/web`) y deja arriba el anterior, sin error. Compilar la web de uat y
  luego la de prod con la misma versión dejaba la de uat en `release/app_x_v1.36.0_web`. Ahora la
  carpeta anterior se borra antes de mover. `Publish-FlutterWeb` no estaba afectado: limpia la
  carpeta antes de compilar.
- **`Invoke-FlutterBuild -Apk` sin `MACSS_FLUTTER_FLAVOR` en un proyecto con flavors** fallaba con
  "No se encontro el APK esperado ... app-release.apk" sin decir por qué. Ahora el error agrega
  "El proyecto tiene flavors: declare MACSS_FLUTTER_FLAVOR en el env file."
- El mensaje de éxito del APK mostraba `./app_x.apk` en lugar de `./release/app_x.apk`.

## [7.0.1] - 2026-11-28

Primera 7.x publicada: la 7.0.0 no llego a PSGallery porque sus pruebas fallaban en el runner.

### Fixed

- Las pruebas de `Invoke-SqlPackage` con variables SQLCMD fallaban en el runner de CI, que no
  tiene `sqlpackage`: Pester solo simula comandos que existen. Ahora definen funciones vacias de
  `dotnet` y `sqlpackage` cuando no estan instaladas y las retiran al terminar. Sin cambios en
  el cmdlet.

## [7.0.0] - 2026-11-28

Release de ruptura. **Un proyecto que hoy despliega con una variable SQLCMD vacia empezara a
fallar** hasta que su env file la declare.

### Changed

- **BREAKING: `Invoke-SqlPackage -Plan`, `-Script` y `-Apply` abortan cuando falta una variable
  SQLCMD.** Hasta ahora el cmdlet pasaba a sqlpackage cada `SQLVAR_<Nombre>` del env file como
  `/v:<Nombre>=<valor>` y no validaba nada. Si el `.sqlproj` declara
  `<SqlCmdVariable Include="X">` y el env file no trae `SQLVAR_X`, el dacpac guarda la variable
  con valor vacio y sqlpackage **no falla**: publica los objetos con `''` en lugar de `$(X)`. El
  DeployReport lo confirma: cero errores, y el plan altera el objeto con la cadena vacia.

  El contrato es el dacpac. Despues de compilar y antes de llamar a sqlpackage (sin conectarse a la
  base), el cmdlet lee las variables que declara el `model.xml` del dacpac y exige que cada una
  tenga `SQLVAR_<Nombre>` no vacia en el env file de `-EnvFile`:

  ```text
  Faltan variables SQLCMD en .env.uat: SQLVAR_ApiBaseUrl, SQLVAR_ArchivosHost. Las declara el .sqlproj; agréguelas al env file.
  ```

  - El error lista **todas** las que faltan y nombra el env file.
  - Una variable presente pero vacia cuenta como faltante. Si el dacpac trae un valor por defecto
    no vacio para ella, se respeta y no se exige.
  - Un `SQLVAR_*` del env file que el dacpac no declara solo advierte; sqlpackage lo ignora.
  - En `-Plan`, si el proyecto tiene `.env.example` y le falta alguna `SQLVAR_<Nombre>` declarada,
    advierte. No aborta, y no compara el resto de las claves.
  - `-Init`, `-Extract`, `-Export` e `-Import` no pasan `/v:` y no cambian.

  **Como adaptarse:**

  1. Corra `Invoke-SqlPackage -Plan -EnvFile <archivo>`: el error nombra las variables que faltan.
  2. Agregue `SQLVAR_<Nombre>=<valor>` por cada una a cada env file que use (`.env`, `.env.uat`,
     `.env.production`, y el secreto de CI si el env file llega por ahi).
  3. Agreguelas tambien a `.env.example`, sin valor, para que el siguiente proyecto las vea.

  Nota: con `Microsoft.Build.Sql`, el `model.xml` del dacpac guarda las variables con `Value=""`
  aunque el `.sqlproj` declare `<DefaultValue>`; en la practica, toda variable declarada debe
  venir del env file.

  Helpers privados nuevos en `SqlPackageHelpers.ps1`: `Get-DacpacSqlCmdVariable` y
  `Test-SqlCmdVariableContract`. Los cubre `test/InvokeSqlPackage.SqlCmdVariables.Tests.ps1`.

## [6.10.0] - 2026-11-26

### Added

- **`Invoke-FlutterBuild -EnvFile`: el entorno de una app Flutter sale del env file (ADR 0018).**
  Hasta ahora el cmdlet compilaba siempre el mismo binario. La app elegia su backend en el codigo
  con un booleano, y compilar para uat obligaba a editar `main.dart` y acordarse de deshacerlo.

  ```powershell
  Invoke-FlutterBuild -Apk -EnvFile .env.uat    # -> release/app_portal_v1.15.0_uat.apk
  ```

  - Cada clave que no empiece con `MACSS_` llega al build como dart-define
    (`--dart-define-from-file`, mediante un JSON temporal que se borra al terminar).
  - `MACSS_FLUTTER_FLAVOR` es el `--flavor` del APK, y el nombre del APK lo lleva. Web y Windows lo
    ignoran.
  - Un env file inexistente falla antes de compilar.
  - Las claves con nombre de secreto (`KEY`, `SECRET`, `PASSWORD`) **avisan**: quedan dentro del
    binario, y el binario se puede descompilar.
  - Sin `-EnvFile`, el build no cambia, salvo que el proyecto tenga `.env.example` (abajo).
- **El `.env.example` de una app Flutter es un contrato que el build hace cumplir (ADR 0018 §8).**
  Si el proyecto lo tiene y declara claves que no son `MACSS_*`, `Invoke-FlutterBuild` falla antes
  de compilar cuando no recibe `-EnvFile` o cuando al archivo le falta alguna clave o la trae
  vacía, y nombra las claves. En `Publish-FlutterWeb` la fila `Dart-defines` del plan pasa a
  `error` y bloquea el `-Apply`. `String.fromEnvironment` sin define devuelve `''` y compila sin
  error: sin el contrato, la app saldría con URLs vacías y el despliegue en verde. Sin
  `.env.example`, nada cambia. Helper `Test-FlutterEnvContract`.

  Nuevo helper privado `FlutterBuildEnv.ps1` (`Get-FlutterBuildEnv`, `New-FlutterDefineFile`,
  `Resolve-FlutterApkOutput`). Lo cubren `test/FlutterBuildEnv.Tests.ps1` y
  `test/Invoke-FlutterBuild.Tests.ps1`, este ultimo con `flutter` simulado.

### Changed

- **`Publish-FlutterWeb` compila con el mismo `-EnvFile` que elige el servidor.** Antes el archivo
  solo daba `MACSS_DEPLOY_SSH_ALIAS`, y podia publicarse en uat un JavaScript compilado contra
  produccion. Ahora sus claves distintas de `MACSS_*` llegan al build. El plan muestra sus nombres,
  nunca los valores, en la fila `Dart-defines`, que pasa a `warn` si alguna tiene nombre de
  secreto. Si el archivo no existe (runner con el alias en el proceso), compila sin defines, como
  antes, salvo que haya contrato.
- **`Invoke-FlutterBuild` falla si `flutter build` falla.** Antes seguia e intentaba mover un
  artefacto que no existia.

## [6.9.1] - 2026-11-25

### Fixed

- **pm2 dejaba los apps anclados al release fisico cuando se desplegaban con ecosystem (#110).**
  Con `ecosystem.config.json` (generado) o `.cjs`/`.js` (a mano), pm2 registraba el app con
  `/opt/app/<app>/releases/<release>` en vez de `/opt/app/<app>/current`. El ecosystem no
  declaraba `cwd`, y pm2 lo resuelve contra el `process.cwd()` del CLI, que Node entrega ya
  resuelto aunque el shell haya entrado por el symlink.

  El despliegue funcionaba igual (cada deploy hace `pm2 delete` + `pm2 start`), por eso pasó
  inadvertido. Lo que fallaba era todo lo que confía en `current` despues:

  - un rollback a mano —devolver `current` al release anterior y `pm2 restart`— seguía
    corriendo el release roto, sin ningún aviso;
  - `pm2 resurrect` tras un reinicio levantaba el release anclado, no el de `current`;
  - `pm2 info` mostraba un release distinto de `current`, y parecía un rollback que nunca
    ocurrió.

  Ahora:

  - `New-Pm2EcosystemJson -WorkingDir` da a cada app un `cwd` absoluto: `current` si no declara
    uno, `current/<cwd>` si es relativo, el suyo si es absoluto. `Publish-NodeApi` lo pasa
    siempre. Los apps con `runtime.env` o `runtime.processes` quedan en `current` desde su
    próximo despliegue, sin tocar su repo.
  - `Manage-NodeProcess.sh` revisa `pm2 jlist` tras el arranque y emite un **AVISO** por cada app
    registrado bajo `releases/`, con la corrección: declarar `cwd` en el ecosystem escrito a
    mano o migrar a `runtime.env`/`runtime.processes`. Es aviso, no error, para no romper
    despliegues existentes.
  - Se descartó `pm2 start <ecosystem> --cwd`: pisa el `cwd` de cada app y rompe los
    ecosystems multi-proceso.

  Cubierto por `test/NewPm2EcosystemJson.Tests.ps1` (resolución de `cwd`) y
  `test/ManageNodeProcessPm2CwdCurrent.container.test.sh`, que cambia `current` de release,
  ejecuta `pm2 restart` y comprueba que corre el release nuevo. ADR 0005 enmendada.

## [6.9.0] - 2026-09-09

### Added

- **`New-SshAccess -PublicKeyFile`: instalar la clave publica de otra persona.** Hasta ahora
  el cmdlet solo sabia dar acceso a quien lo ejecutaba: generaba el par, lo instalaba y
  registraba el alias en el `~/.ssh/config` local. Para dar `ssh prod` a un tecnico de
  soporte con una cuenta compartida (`soporte`) eso obligaba a generar la clave privada en
  la maquina del operador y enviarsela, o a instalar el `.pub` a mano con el script.

  Ahora el flujo es el correcto: el colega genera su par (`ssh-keygen`), envia **solo el
  `.pub`**, y el operador con acceso de bootstrap lo instala:

  ```powershell
  New-SshAccess -PublicKeyFile .\prod.pub -Server prod -HostName 192.0.2.18 -User soporte `
                -BootstrapUser admin -BootstrapIdentityFile ~/.ssh/prod
  ```

  El cmdlet valida el archivo antes de tocar el servidor (rechaza una clave PRIVADA enviada
  por error y cualquier cosa que no sea una unica linea `<tipo> AAAA... [comentario]`),
  instala por el mismo `Install-AuthorizedKey.sh` (sudo implicito cuando el bootstrap no es
  el usuario destino), **no** genera clave, **no** toca el `~/.ssh/config` del operador y
  **no** verifica el login (la privada no esta en esta maquina): devuelve `Verified = $false`
  e imprime el bloque `Host` que el colega pega en SU config. `-Server` pasa a ser opcional
  en este modo y solo nombra el alias de ese bloque. Avisa si la clave viene sin comentario,
  porque el comentario es lo que permite revocarla despues con `Remove-SshAccess`.

  Nuevo helper privado `Read-SshPublicKeyFile` (validacion + huella SHA256), cubierto por
  `test/SshAccessPublicKeyFile.Tests.ps1` con el paso remoto mockeado.

## [6.8.5] - 2026-08-18

### Changed

- **`-Init` deja de generar proyectos que administran las opciones de la base de datos.** La
  plantilla ahora incluye `ScriptDatabaseOptions: false` (ADR 0016).

  `sqlpackage` trae esa propiedad activa por omision: antes de tocar una sola tabla compara las
  opciones de base de datos del modelo contra las del servidor y emite un `ALTER DATABASE` por
  cada diferencia. Como el proyecto no declara el modelo de recuperacion —no es suyo—, el dacpac
  emitia el default de DacFx:

  ```sql
  ALTER DATABASE [...] SET RECOVERY FULL WITH ROLLBACK IMMEDIATE;
  ```

  Medido en produccion el 2026-08-17: el DBA puso cuatro bases en SIMPLE y el despliegue las
  devolvio a FULL. El `WITH ROLLBACK IMMEDIATE` ademas corta las transacciones abiertas de la
  aplicacion — no es un efecto secundario, es la forma en que se aplica el cambio.

  Lo que hace que esto durara meses: el `DeployReport` **no lo declara**. Sale `<Alerts />`
  vacio. La compuerta de revision mostraba un plan limpio de un despliegue que empezaba
  cambiando la politica de respaldo. Un test protege ahora la plantilla, porque la revision del
  plan no puede.

  Es la hermana de la ADR 0013: las cuentas y las opciones de base de datos son las dos caras de
  la misma frontera. El repositorio versiona el esquema de la aplicacion; la instancia la
  administra el DBA.

  Los `sqlpackage.yaml` ya versionados **no** se corrigen solos.

## [6.3.1] - 2026-08-08

### Changed

- **La verificacion post-despliegue ahora confirma el exito en voz alta**, en vez de limitarse a
  no fallar:

  ```
  Verificado: 5 contenedor(es) corriendo v0.1.0+cef4a6e
  ```

  Callarse al pasar deja al operador sin poder distinguir "verifique y esta bien" de "la
  verificacion ni siquiera corrio". Paso de verdad: un despliegue no menciono la verificacion
  porque la sesion de PowerShell tenia cargada una version anterior del modulo, y eso solo se
  descubrio por otro detalle de la salida.

  Toda esta funcion existe porque un `Deploy completado` sin evidencia resulto ser mentira; un
  exito silencioso repite el mismo patron un nivel mas abajo.

## [6.3.0] - 2026-08-07

### Added

- **`Publish-DockerStack` verifica que lo que corre sea lo que instalo, y aborta si no.** El
  healthcheck pregunta si el servicio responde, y el servicio *anterior* responde igual de bien:
  por eso 6.2.2 se desplego en verde con la configuracion vieja corriendo. La verificacion nueva
  pregunta otra cosa, y sobre las rutas de los mounts, no sobre fechas: ningun contenedor del
  proyecto puede montar un directorio de release que no sea el recien instalado.

  Detecta la clase entera del problema sin importar su causa, incluido el caso que
  `--force-recreate` habria tapado: un compose que declara rutas absolutas contra `current`.

  El mensaje distingue las dos causas, porque el remedio **no** es el mismo:

  | Sintoma | Remedio |
  |---|---|
  | Contenedor atado a un release anterior | recrear el servicio |
  | Mount declarado contra el symlink `current` | corregir el compose: recrear no arregla nada |

### Changed

- Un despliegue cuyo compose apunte a `current` **ahora falla**, incluso el primero, donde el
  contenido todavia es el correcto. Es deliberado: esa declaracion sirve config vieja en el
  despliegue siguiente, en silencio. Se prefiere exponerla a que siga latente.

## [6.2.2] - 2026-08-07

### Fixed

- **`Publish-DockerStack -Apply` reportaba "Deploy completado" sin aplicar los cambios de
  configuracion.** El script remoto hacia `cd` al symlink `current` antes de invocar a Compose.
  Compose toma ese directorio como raiz de los bind mounts relativos y guarda la ruta sin
  resolver symlinks, asi que un `./conf` resolvia siempre a `.../current/conf`: una cadena
  identica en todos los releases. Sin diferencia que detectar, Compose no recreaba el contenedor,
  y el mount vivo seguia apuntando al release anterior porque el kernel resolvio el symlink al
  crearlo. El despliegue terminaba en verde, healthcheck incluido, con la configuracion vieja
  corriendo. Afectaba a todo despliegue cuyo unico cambio fuera configuracion montada por bind
  mount, que es el caso mas frecuente en un stack ya estable.

  Compose ahora corre desde el directorio real del release. La ruta cambia en cada uno, Compose
  ve la diferencia y recrea **solo los servicios afectados**. `current` se mantiene como puntero
  para el operador; los contenedores ya no dependen de el.

  Detectado en produccion el 2026-08-07: una regla de alerta de Prometheus desplegada y nunca
  aplicada. Analisis en ccisnedev/devops#77.

- **El rollback documentado tenia el mismo defecto.** El mensaje final indicaba repuntar el
  symlink y correr `docker compose up -d` desde `current`, lo que por la misma razon habria
  terminado en verde sin revertir nada. Ahora entra al directorio del release anterior.

## [6.2.1] - 2026-08-06

### Fixed

- **`Publish-DockerStack -Apply` pedia confirmacion sin decir a donde desplegaba.** Al migrar a
  ADR 0010 se retiro `server:` de `stack.yaml`, pero las lineas que mostraban el destino siguieron
  leyendo `$cfg.Server` --ahora `$null`-- y la resolucion del alias quedo *despues* del prompt. El
  resultado era `Apply this change? (Deploy stack '...' to '' (build:server))`. Confirmar un
  despliegue sin ver el destino anula el gate de ADR 0002. La resolucion pasa a ocurrir antes de
  mostrar y de confirmar.

- Por la misma causa, los mensajes de **fallo de healthcheck y de rollback** imprimian `ssh ` sin
  alias, justo en el momento en que hacen falta.

- **El plan saltaba numeros de paso.** Estaban escritos a mano, asi que omitir un paso condicional
  producia `1, 3, 4, 5`. Un plan que salta un numero invita a preguntarse que fue del 2 y si fallo
  en silencio. Ahora se enumeran al imprimir, desde una lista.

## [6.2.0] - 2026-08-05

### Changed

- **La plantilla de `Invoke-SqlPackage -Init` deja de administrar las cuentas de la instancia**
  (ADR 0013). `DropPermissionsNotInSource` y `DropRoleMembersNotInSource` pasan a `false`, y se
  agrega `DoNotDropObjectTypes: "Logins;Users"`.

  Para SqlPackage un usuario de BD es un objeto como cualquier otro: con la plantilla anterior,
  `DropObjectsNotInSource` eliminaba toda cuenta que no estuviera en el modelo --y las cuentas
  nominales y las de otras integraciones no estan en el modelo de ningun proyecto--. Medido en un
  repo real: agregar tres columnas a una tabla habria borrado **7 usuarios de produccion**, dos de
  ellos cuentas de servicio en uso, con sus 12 membresias de rol y 8 permisos. De cinco repos
  auditados, cuatro tenian la exposicion y ninguno la habia advertido.

  El plan lo declaraba, y aun asi no servia de aviso: iba mezclado entre los cambios esperados,
  en una lista que se lee por encima buscando el `Alter` que uno fue a buscar.

  Las tres propiedades son una sola decision: proteger al usuario sin proteger sus permisos y sus
  roles lo deja sin acceso igual, con la cuenta viva pero vacia. Solo bloquean el `DROP`; el
  proyecto sigue creando y actualizando las cuentas de servicio que si declara.

  Dos restricciones de sqlpackage quedan cubiertas por tests, porque ambas fallan el despliegue
  entero: `DoNotDropObjectTypes` solo es valida con `DropObjectsNotInSource: true`, y
  `RoleMembership` no puede ir en esa lista mientras `DropRoleMembersNotInSource` sea `true`.

  **La plantilla solo aplica a proyectos nuevos**: los `sqlpackage.yaml` ya versionados hay que
  revisarlos uno por uno. `Invoke-SqlPackage -Plan` lo detecta --contra produccion tambien, que es
  donde las cuentas son distintas y donde duele--.


## [6.1.0] - 2026-08-05

### Added

- **El banner anuncia la version del modulo**: `Publish-FlutterWeb — macss-devops v6.1.0`.

  No es decoracion. PowerShell no recarga un modulo ya importado aunque haya una version mayor
  instalada, asi que una sesion puede estar ejecutando codigo viejo sin que nada lo indique: el
  reporte sale con el formato de una version y el comportamiento de otra. Paso de verdad --una
  6.0.1 quedo por delante de la 6.0.3 y el plan omitia una fila sin explicacion-- y diagnosticarlo
  obligo a inspeccionar `Get-Module` a mano. Con la version en pantalla se ve de entrada.

### Fixed

- **El marco del banner no cerraba.** Estaba escrito a mano y a la linea del texto le faltaba un
  espacio: 51 caracteres frente a 52 de los bordes. Ahora el ancho se calcula y el texto se centra,
  con tests que comprueban que las tres lineas miden lo mismo, que cada una abre y cierra con su
  esquina, y que los margenes no difieren en mas de uno.

- Los cinco cmdlets comparten `Show-MacssBanner` en vez de dibujar cada uno el suyo. Los titulos
  eran inconsistentes --`pgschema`, `SqlPackage`-- y ahora nombran el cmdlet tal como se invoca.

## [6.0.3] - 2026-08-05

### Changed

- **El template de `publish.yaml` ya no trae `port: 4000`, sino `port: <PORT>`.** Un numero
  plausible por defecto se queda tal cual y acaba desplegando contra un puerto que nadie sirve.
  El placeholder obliga a una decision.

### Added

- **`-Plan` valida el puerto declarado.** Si `publish.yaml` no trae un entero entre 1 y 65535
  --el placeholder incluido-- falla antes de tocar el servidor, con un mensaje que dice que
  poner. Sin esto el placeholder solo habria cambiado un error silencioso por otro.
- **`-Plan` contrasta el puerto declarado con el que el site escucha de verdad.** Si no coinciden
  emite una advertencia que nombra ambos. No es bloqueante: con el `root` correcto el deploy
  funciona igual. Pero el puerto declarado se usa en la verificacion final por HTTP, asi que un
  valor equivocado hace que el reporte compruebe algo que no es el sitio, y deja el repo
  documentando un puerto que nadie sirve.

## [6.0.2] - 2026-08-05

### Fixed

- **El plan no detectaba que el site de nginx no sirviera desde `current`.** Solo comprobaba que
  el archivo de configuracion existiera, y reportaba *"config existe (no se modifica)"* en nivel
  informativo. En un site con `root /var/www/<app>;` --plano, sin symlink-- el deploy creaba la
  release, movia `current`, imprimia `DEPLOYED` y terminaba en verde **sin cambiar lo que ve el
  usuario**. Un exito falso que nada en la salida delataba.

  Ahora el sondeo compara el `root` del site contra `<webroot>/<app>/current` y, si no coincide,
  emite una fila de severidad `error`. Por ADR 0009 eso es un bloqueante: `-Apply` aborta antes de
  compilar, con `-Force` como escape explicito. Tampoco anuncia ya "crear configuracion nginx",
  porque el archivo existe: apunta mal, que es otra cosa.

- **`-Init` de `Publish-FlutterWeb` sembraba `PORT=8080` y `NODE_ENV=production`.** Son claves de
  una API Node que en una web estatica no lee nadie, y `PORT` ademas confunde porque el puerto de
  nginx vive en `publish.yaml`. `Add-EnvDeployKey` gana `-NodeDefaults`, que solo pide
  `Publish-NodeApi`.

## [6.0.1] - 2026-08-05

### Fixed

- **`Invoke-SqlPackage` no usaba el resolvedor de identidad que 6.0.0 introdujo.**
  `Resolve-SqlDbIdentity` estaba implementado y con tests en verde, pero el cmdlet nunca lo
  llamaba: seguia exigiendo `DB_NAME` en el env. Al retirar esa clave --que es justo lo que ADR
  0011 pide hacer-- el cmdlet fallaba con *"Faltan variables en .env. Se requieren: DB_SERVER,
  DB_NAME, DB_USER, DB_PASSWORD"*, y el reporte mostraba `Base datos:` vacio.

  `Build-SqlPackageArgs` recibe ahora el nombre resuelto por parametro y ya no lo lee del entorno;
  el env vuelve a ser solo conexion y credenciales. Cuando `DB_NAME` actua como override
  legitimo (DB Tier-1), el encabezado lo dice: `Base datos: dev_local  (override de DB_NAME; el
  proyecto declara 'PORTAL')`.

  Probar que un helper funciona no prueba que alguien lo use. Se agregan tests que asertan el
  **cableado**: que `Invoke-SqlPackage` referencia `Resolve-SqlDbIdentity`, que `Invoke-PgSchema`
  referencia `Resolve-PgDbIdentity`, y que el helper de argumentos ya no exige `DB_NAME`.

## [6.0.0] - 2026-08-05

Release de ruptura. **Invocaciones y archivos de configuración que hoy funcionan dejarán de
funcionar hasta migrarlos.** Todo lo que rompe falla con un mensaje que dice qué poner en su lugar
y dónde; abajo está el procedimiento completo.

Las tres rupturas van juntas a propósito: quien tenga que recorrer sus env files, que los recorra
una sola vez.

### Changed

- **El destino de despliegue se llama por lo que es: `MACSS_DEPLOY_SSH_ALIAS`** (antes
  `MACSS_DEPLOY_SERVER`). ADR 0010. `MACSS_DEPLOY_SERVER` y `DB_SERVER` se llamaban igual y
  significaban cosas incompatibles —un alias que solo existe en el `~/.ssh/config` de quien
  despliega, y una IP resoluble desde cualquier parte—. El nombre nuevo se autodocumenta: si
  alguien pone una IP ahí, salta a la vista que está mal. Se conserva el prefijo `MACSS_DEPLOY_`
  porque es el contrato del filtro que impide que el metadato de despliegue viaje al servidor.
- **`Publish-FlutterWeb` y `Publish-DockerStack` adoptan `-EnvFile`.** El destino sale del env file
  gitignored, no de `publish.yaml` ni de `stack.yaml`. Un alias SSH es *machine-local*: versionarlo
  hace que el repo no sea portable y obliga a editar un archivo del repo para cambiar de entorno.
  La clave `server:` desaparece de ambos templates.
- **`Invoke-PgSchema` gana `-EnvFile`** en `-Plan`, `-Apply`, `-Dump` y `-Script`, en paridad con
  `Invoke-SqlPackage`. **No** adopta alias SSH: su destino es un endpoint de red, no un host al que
  saltar.
- **La identidad de la base sale del archivo de proyecto** (ADR 0011). SQL Server la lee de `<Name>`
  del `.sqlproj`; PostgreSQL, de `database:` en `pgschema.yaml`. `DB_NAME` era idéntico en `.env` y
  `.env.production` en todos los repos medidos: identidad duplicada, no configuración. `DB_NAME`
  sobrevive como **override explícito** para las DB Tier-1 desechables (`dev_<nombre>`), y el plan
  lo muestra marcado como tal.
- **Una deprecación falla; no avisa y continúa** (ADR 0012). El aviso blando no retrasa la ruptura:
  la vuelve permanente. La prueba estaba en esta misma suite, donde el warning de
  `-Publish`/`-DeployReport` se imprimía decenas de veces sin que nadie migrara.
- **`deploy.yaml` deja de ser fallback de `publish.yaml`** y pasa a fallar. El aviso anterior era un
  `Write-Host`: ni se capturaba con `-WarningVariable` ni aparecía en un log de CI.

### Removed

- **Alias `-Publish` y `-DeployReport`.** Use `-Apply` y `-Plan`. En contexto desatendido, `-Apply`
  requiere `-AutoApprove` (ADR 0002 §4).
- **`Publish-FlutterWebLegacy`.** Use `Publish-FlutterWeb`.
- **`Resolve-DeployTarget`** (helper privado), reemplazado por `Resolve-DeployTargetFromEnv`.
- **`PGDATABASE` del env** de `Invoke-PgSchema`, movido a `pgschema.yaml`.

### Added

- `Deny-DeprecatedUsage`: única vía de producir un error de deprecación, para que ningún mensaje
  quede a criterio de quien escribe el `throw`.
- `Resolve-DeployTargetFromEnv`, `Resolve-SqlDbIdentity`, `Resolve-PgDbIdentity`.
- `database:` en el template de `pgschema.yaml`.

### Fixed

- **La suite no estaba aislada del módulo publicado.** `Remove-Module` por nombre quita *una*
  versión, así que el módulo instalado en `PSModulePath` podía quedar cargado junto al del repo y
  ganar la resolución de nombres: los tests pasaban a medir el módulo instalado en vez del código
  bajo prueba.

### Migración

**1. Renombrar la clave de destino** en cada `.env` y `.env.production` de los repos con
`Publish-NodeApi`, `Publish-FlutterWeb` o `Publish-DockerStack`:

```diff
- MACSS_DEPLOY_SERVER=prod
+ MACSS_DEPLOY_SSH_ALIAS=prod
```

El valor no cambia: sigue siendo el alias de `~/.ssh/config`. Son archivos **gitignored**: hay que
tocarlos en cada estación de trabajo y en cada servidor. Los `.env.example` de `agenda`, `tienda` y
`catalogo` sí están versionados y van por commit.

**2. Sacar `server:` de los archivos versionados** y llevar su valor a la clave de arriba:

```diff
  # publish.yaml (Flutter Web) / stack.yaml (Docker)
- server: prod
```

**3. Retirar `DB_NAME` del env** cuando solo repita el nombre del `.sqlproj`. Consérvelo únicamente
si apunta a una base distinta (Tier-1).

**4. Mover `PGDATABASE`** del `.env` a `pgschema.yaml`:

```diff
  # pgschema.yaml
+ database: mi_base
```

**5. Actualizar las invocaciones:**

```diff
- Publish-NodeApi -Publish
+ Publish-NodeApi -Apply -AutoApprove          # -AutoApprove en CI y scripts desatendidos
- Publish-FlutterWeb -DeployReport
+ Publish-FlutterWeb -Plan
```

**6. Renombrar `deploy.yaml` a `publish.yaml`.** El contenido no cambia.

> **Nota para CI:** el runner fija la versión del módulo en su `Dockerfile`
> (`Install-Module macss-devops -RequiredVersion ...`). Suba ese pin a `6.0.0` y republique el
> runner **después** de migrar los repos, no antes.

## [5.8.0] - 2026-07-31

### Added
- **Artefacto de plan + paridad `-Plan`/`-Apply` (ADR 0009)**. Nuevo helper compartido
  `Private/DeployPlan.ps1`: un objeto de plan común (`New-DeployPlan`/`New-DeployPlanRow`),
  **un solo renderer** (`Show-DeployPlan`) usado por `-Plan` **y** `-Apply`, y un escritor de
  reporte markdown (`Save-DeployPlan`/`Format-DeployPlanMarkdown`).
  - `-Plan` ahora **persiste** un reporte de cambios en `.macss/plans/<cmdlet>-<target>-<ts>.md`
    (gitignored; override con el modelo `-OutFile`, estilo `terraform plan -out`).
  - `-Apply` ahora **muestra el mismo plan que `-Plan`** (mismo sondeo del servidor) antes de
    confirmar, cumpliendo por fin el ADR 0002 §"Confirmation flow" paso 1 ("reuse the -Plan
    rendering"). `-Apply` **no** escribe reporte.
  - Recompute en vivo (no plan bloqueado): el reporte es un snapshot; un `-PlanFile` bloqueado
    queda diferido.
- **`-Apply` aborta ante bloqueantes del plan**. Una fila de severidad `error` significa que el
  deploy ya se sabe fallido (hoy: el puerto de nginx ocupado por otro proceso). Antes solo se
  pintaba en rojo y el deploy seguía: bajo `-AutoApprove` nadie lee la pantalla, así que se
  compilaba y subía el artefacto para fallar al final. Ahora `Get-DeployPlanBlocker` los extrae y
  `-Apply` falla limpio **antes** de confirmar y compilar, nombrando cada bloqueante; **`-Force`**
  es el escape explícito. Misma lección que el guard de puerto de pm2 (5.7.0).
- **Test de contenedor del plan** (`test/PublishFlutterWebPlan.container.test.ps1`, ADR 0009
  REQ-5). Contra un sshd real en contenedor, ejercita el sondeo en tres escenarios —greenfield,
  release+nginx existentes, y puerto ocupado por un proceso real— y comprueba filas, severidades,
  número de acciones, el reporte escrito y el bloqueante detectado de punta a punta.

### Changed
- **`Publish-FlutterWeb` migrado como referencia** al nuevo modelo. Su `-Apply` deja de confirmar
  a ciegas: enseña versión `current`, si la release existe y el estado de nginx, igual que `-Plan`.
  Builder `Private/FlutterWebPlan.ps1` compartido por ambas ramas, partido en `Invoke-FlutterWebProbe`
  (I/O por SSH) y `ConvertTo-FlutterWebPlan` (puro), de modo que la asignación de severidad —la que
  decide si un deploy se bloquea— se testea sin servidor.
- **`Save-DeployPlan` crea `.macss/.gitignore` con `*`** (patrón `.terraform/`). El reporte lleva
  alias e IP del servidor; antes dependía de que cada proyecto consumidor recordara ignorarlo.
- **`-Timestamp` fija también el nombre del archivo** del reporte, no solo su cuerpo: antes una
  llamada "determinista" seguía generando un nombre distinto en cada ejecución.
- **El reporte markdown escapa `|` y saltos de línea** en las celdas. Irrelevante para Flutter Web,
  necesario antes del rollout a cmdlets cuyos valores son menos dóciles (nombres de objetos SQL).

### Notes
- Rollout pendiente a `Publish-NodeApi`, `Publish-DockerStack`, `Invoke-SqlPackage`,
  `Invoke-PgSchema` (mismo patrón; requieren validación con tests de contenedor).
- `-Apply` ahora abre una conexión SSH **antes** de pedir confirmación (el sondeo alimenta el plan
  que se muestra). Es read-only, pero un `-Apply` cancelado ya habrá contactado al servidor.

## [5.7.1] - 2026-07-23

### Fixed
- **`Install-FlutterWeb.sh`: bloque de symlink duplicado**. El paso «6. Actualizar symlink
  current» (más un `chmod -R 755` colgante) estaba repetido literalmente al final del script,
  ejecutando `ln -sfn` y los `echo DEPLOYED:` dos veces por deploy. Inofensivo (idempotente)
  pero ruidoso: la salida mostraba «Release anterior» apuntando a la release recién creada y
  un `DEPLOYED:` doble. Eliminada la repetición; el script deja el mismo estado con una sola
  pasada. Detectado durante el despliegue limpio de `tienda` a prod (2026-07-23).

### Added
- **Test e2e de contenedor para Flutter Web** (`test/PublishFlutterWeb.e2e.container.test.sh`).
  En un contenedor Linux limpio con nginx real (shim de `systemctl`), ejercita
  `Install-FlutterWeb.sh` + `Configure-NginxSite.sh` juntos y prueba que el sitio **sirve** de
  verdad: `/` → 200, `version.json`, y fallback SPA (deep-link → 200). Incluye el guard de
  regresión del bloque duplicado (**`DEPLOYED` aparece exactamente una vez**) y la idempotencia de
  nginx (segundo run → `NGINX:EXISTS`). Antes no había cobertura de contenedor para Flutter Web.

## [5.7.0] - 2026-07-22

### Fixed
- **Guard de handoff de puerto (pm2)**: antes de `pm2 start`, `Manage-NodeProcess.sh` espera
  (acotado, `PORT_FREE_TIMEOUT`, default 15s) a que el `PORT` quede libre. Un restart de la
  propia app libera el puerto en <2s y el deploy continúa; pero si un proceso **ajeno** (p. ej.
  un git-clone/legacy en el mismo host) sigue reteniéndolo, el deploy **falla limpio** nombrando
  el puerto, en vez de dejar que pm2 entre en un crash-loop `EADDRINUSE`.
  Motivado por el incidente 2026-07-22: un cutover con el legacy aún escuchando produjo 254
  reinicios `EADDRINUSE` en `:3020` (~1h de archivos sin servir para los consumidores del file server
  servidos vía ese puerto). Con el guard, ese cutover habría fallado con un solo mensaje claro.
  Aplica a los dos caminos de pm2 (config-as-code y arranque directo). Probe TCP portable
  (`/dev/tcp`), sin dependencias nuevas. Test de contenedor nuevo.

## [5.6.0] - 2026-07-22

### Deprecated
- **`Publish-FlutterWebLegacy`**: queda deprecado y emite un `Write-Warning` al invocarse.
  Reemplazado por `Publish-FlutterWeb` (releases inmutables versionadas + rollback vía symlink
  `current`). Legacy ejecuta `sudo rm -rf /var/www/<name>/*` (borra sub-apps y releases previas),
  no versiona y no permite rollback. Sigue disponible por retrocompatibilidad (aún lo usan
  operaciones y tienda) y **se eliminará en la próxima versión major** una vez migrados
  sus consumidores. La función gana `[CmdletBinding()]` (habilita common params, no-breaking).

### Added
- **ADR 0007**: `Publish-FlutterWeb` adopta el destino-desde-env-file (`-EnvFile` +
  `MACSS_DEPLOY_SERVER`) por paridad con `Publish-NodeApi` (ADR 0004). Documenta la decisión y
  sus particularidades de web estática (no sube `.env`; el env file es solo selector de destino).
  Implementación trackeada en #54.

## [5.5.0] - 2026-07-21

### Added
- **Topología de procesos declarativa (ADR 0005)**: `publish.yaml` acepta `runtime.env`
  (env no-secreto, versionado) y `runtime.processes` (uno o varios procesos: api + worker).
  Con el supervisor pm2, `Publish-NodeApi` renderiza un `ecosystem.config.json` (config-as-data)
  vía `New-Pm2EcosystemJson` y lo coloca en el release. El schema es la intersección
  systemd ∩ pm2 (name/script/cwd/env); rechaza claves pm2-only (instances/cluster,
  cron_restart, watch, max_memory).

### Fixed
- **pm2 config-as-code en proyectos ESM (`type:module`)**: la detección resuelve por
  precedencia `ecosystem.config.json` → `.cjs` → `.js`. Un `ecosystem.config.js` ESM ya no
  rompe pm2 con "No script path"; el JSON generado lo carga nativo. El `.cjs` queda como
  válvula de escape para configs con lógica.

### Notes
- Retrocompatible: los `ecosystem.config.js` (CommonJS) existentes y los proyectos systemd
  single-process no cambian. La generación del JSON es opt-in (solo con `runtime.env`/
  `runtime.processes`).

## [5.4.0] - 2026-07-16

### Added
- **`Publish-NodeApi -PushShared`**: provisiona los `sharedPaths` declarados en `publish.yaml`
  mediante `Push-Shared.sh`, con reemplazo limpio del contenido en destino.

### Changed
- **`-Plan` muestra acciones verificadas**: el plan ahora refleja el build real y el env file
  resuelto, en lugar de acciones asumidas.
- **`Install-NodeApi.sh` endurece el guard de `sharedPaths`**: falla explícitamente si la lista
  llega vacía, en vez de continuar silenciosamente.

## [5.3.8] - 2026-07-07

### Changed
- **Deploy target moved out of `publish.yaml` into the gitignored env file (ADR 0004).**
  The target server was an SSH alias in the *versioned* `publish.yaml` — but an alias is
  **machine-local** (each workstation/CI names the same environment differently), so committing
  it coupled the shared repo to one machine. Following how kubectl/docker-context/Terraform
  keep environment identity separate from the local connection binding, the target now lives in
  the (already gitignored, already per-environment) **env file** under a namespaced key
  **`MACSS_DEPLOY_SERVER`** (an alias in the operator's `~/.ssh/config`). The environment is
  selected at invocation with **`-EnvFile <path>`** (default `.env`; prod is explicit:
  `-EnvFile .env.production`) — so switching or adding a target is a local, gitignored change,
  never a PR. A bare `-Apply` targets `.env` (the developer's own / pre-prod), so **production
  is never the default**. `MACSS_DEPLOY_*` keys are **stripped from the `.env` uploaded** to the
  server (deploy-time metadata, not app runtime config). `-Init` scaffolds `MACSS_DEPLOY_SERVER=`
  into both `.env` and `.env.production`. `publish.yaml` keeps only the portable deploy contract.
  New helpers `Resolve-DeployTarget`, `Remove-DeployOnlyEnvKeys`, `Add-EnvDeployKey` (Pester
  REQ-11..15); validated end-to-end on pre-prod (target from env, `.env` uploaded without
  `MACSS_DEPLOY_*`, crypto `/agenda_detalle_mes` → 200, 0 restarts).
- **`Invoke-SqlPackage` gains `-EnvFile`** (same environment-selection model): the SQL server
  credentials already lived in `.env`; `-EnvFile` (default `.env`) lets you pick the environment
  (`.env` / `.env.production`) at invocation instead of the hard-coded `.env`. Validated e2e
  against SQL Server 2022 **in a container** (`test/InvokeSqlPackage.container.test.ps1`):
  `-Apply -EnvFile .env.container` builds the SQL project and deploys the table to the
  containerized server, while a bare `-Plan` (default `.env` pointing at a dead server) fails to
  connect — proving `-EnvFile` genuinely selects the target file, not a hard-coded path.

### Removed
- **`-Server` override and the `servers:` allowlist (5.3.7) — superseded by ADR 0004.** Their
  sole consumer (portal, on a branch) migrated to `MACSS_DEPLOY_SERVER` in the same change. The
  allowlist re-introduced the very friction `-Server` was meant to remove (duplicating the
  default; a PR to add a new target), and the alias-in-`publish.yaml` was not portable.

## [5.3.7] - 2026-07-07

### Added
- **`-Server` override: pick the deploy target at invocation time (no PR to switch env).**
  The target server is a deploy-time decision, not a property of the code, but it lived only
  as `server:` in the versioned `publish.yaml` — so alternating pre-prod↔prod meant editing
  and committing the file (a PR on a protected main, polluting history). `Publish-NodeApi` now
  accepts `-Server <alias>` (on `-Apply` and `-Plan`) that overrides `publish.yaml`'s `server`.
  Precedence: `-Server` → else `publish.yaml server:`. The committed `server:` stays as the
  **default** (a bare deploy still goes to a known target — the original mis-target guardrail),
  and `publish.yaml` may declare an optional **`servers:` allowlist**; the chosen target (default
  or `-Server`) must be in it, so a `-Server` that's mistyped or copied from another project
  **fails fast** instead of deploying to the wrong host. Covered by new Pester specs (REQ-10,
  `Resolve-DeployServer`).

## [5.3.6] - 2026-07-07

### Added
- **build:false: `runtime.sharedPaths` for gitignored runtime files (secrets/keys).** A
  build:false release ships only what's in git (`git archive HEAD`), so files the app reads
  at runtime but that are **not** versioned — RSA keys, certs, credentials — were absent from
  the release. The app would boot and pass `/health` (which doesn't touch them) but then
  **crash on the first real request** that needs them (`ENOENT`), pm2 crash-loops, and the
  reverse proxy sees the port down → 5xx. Surfaced deploying portal: `utils/cripto.js` reads
  `./key/privatekey.pem` (gitignored `*.pem`) → unhandledRejection → crash-loop → nginx 503,
  while `/health` stayed green. `publish.yaml` now accepts `runtime.sharedPaths: [<path>, ...]`:
  each path is staged **once** by the operator under `<remoteRoot>/<name>/shared/<path>` (never
  in git) and `Install-NodeApi.sh` symlinks it into every release. If a declared shared path
  isn't staged, the install **fails fast (exit 6)** with a clear message instead of shipping a
  release that would crash-loop. `.env` continues to be handled as before (copied per release).
  Covered by new Pester specs (REQ-9, `Resolve-NodeRuntime.SharedPaths`).

## [5.3.5] - 2026-07-07

### Fixed
- **build:false: deploying from a subdirectory of the repo (monorepo) produced an empty
  package and failed with "entrypoint not versioned in git".** The packaging ran
  `git -C <cwd> archive HEAD:<prefix>` with git's cwd set to the component subdir (e.g.
  `code/api`), so git resolved `HEAD:<prefix>` **relative to the cwd** (`<prefix>/<prefix>`) —
  an inexistent tree → empty tar → the entrypoint check tripped (exit 3). Extracted the
  packaging into `Export-GitSubtreeTar`, which runs `git archive` from the repo **toplevel**
  (`--show-toplevel`) with the treeish from `--show-prefix`, archiving the component subtree
  with its files at the tar root. Depth-agnostic: works whether the api is at the repo root
  or N folders deep — you still just `cd` into the api folder and run the cmdlet.
- **build:false clean-worktree guard blocked on unrelated changes elsewhere in the repo.**
  `Test-CleanWorktree` ran `git status --porcelain` with no pathspec (whole repo), so in a
  monorepo an uncommitted file in *another* component (`code/db`, `code/app`, `docs/…`) would
  block the api deploy. It now scopes to `-- .` (the component subtree); when `-Path` is the
  repo root the behavior is unchanged.

Both surfaced while deploying portal's `code/api` from the new monorepo. Covered by new
Pester specs (REQ-7 scoped worktree ×3, REQ-8 subdir packaging ×2).

## [5.3.4] - 2026-07-03

### Fixed
- **pm2 (config-as-code) kept running the previous release after a deploy.** Immutable
  deploys swap the `current` symlink to the new release dir, but `pm2 startOrReload` did a
  graceful reload that reuses each app's already-resolved script realpath (the *previous*
  release), so the process kept executing the old code even though `current`, the source and
  the `RELEASE` file all pointed at the new release. `Manage-NodeProcess.sh` now does
  `pm2 delete` + `pm2 start` on the ecosystem file so pm2 re-resolves the script through the
  updated `current` symlink and actually runs the new release (brief restart; a zero-downtime
  reload would need cluster mode + a stable non-symlinked script path). Covered by a new Docker
  container test (`ManageNodeProcessPm2Symlink.container.test.sh`): two releases behind a
  `current` symlink, swap the symlink, assert the live process serves the new release.

## [5.3.3] - 2026-07-03

### Fixed
- **build:false: clear, actionable error when the source has no committed lockfile.**
  `npm ci` (used for reproducible production installs) requires a `package-lock.json` /
  `npm-shrinkwrap.json`, and build:false ships from `git archive HEAD` (tracked files only).
  When the lockfile was gitignored/untracked it was absent from the package and `npm ci`
  failed deep in WSL with a cryptic `EUSAGE`. `Build-NodeApiPackage.sh` now checks for a
  versioned lockfile up front and exits with a message telling the user to commit it
  (un-gitignore → `git add` → re-run) — no silent `npm install` fallback, so releases stay
  reproducible. Container test extended: source without a lockfile → exit 5 + actionable
  message. Validated by a real end-to-end deploy of the plain-JS `portal` API to pre-prod
  (WSL `npm ci` of `oracledb`/`mssql` → scp → pm2 → live `/health` 200).

## [5.3.2] - 2026-07-03

### Fixed
- **build:false packaging no longer mutates the working tree, and works on WSL.** The
  production `npm ci --omit=dev` previously ran **in place** in the project directory: on a
  Windows host that meant running it over `/mnt/c` (drvfs) inside WSL, which failed with
  `EIO` on `unlink` (e.g. deleting the pre-existing `oracledb-*-win32-x64.node`); and on any
  host it stripped the developer's `devDependencies` from their local `node_modules`.
  Packaging now runs in an **ephemeral `mktemp` dir** (native ext4, never drvfs, never the
  working tree) via a new `Build-NodeApiPackage.sh`: `git archive HEAD` → temp dir →
  `npm ci --omit=dev` → tar. Same script drives both the WSL (Windows host) and native (Linux
  host) paths. Covered by a new Docker container test
  (`BuildNodeApiPackage.container.test.sh`): build in a throwaway dir, `--omit=dev` honoured,
  source tree untouched, missing-entrypoint rejected.

## [5.3.1] - 2026-07-02

### Fixed
- **Publish-NodeApi `-Apply` (build:false) crashed with "Cannot convert String to
  SwitchParameter".** The local variable `$plan` (holding `'wsl'`/`'native'` from
  `Get-ProdModulesPlan`) collided with the cmdlet's own `[switch]$Plan` parameter — PowerShell
  variable names are case-insensitive, so `$plan = 'wsl'` tried to assign a String to the
  `[switch]` parameter variable and threw. The error surfaced only inside the full cmdlet (the
  `$Plan` parameter is in scope there), so unit/harness/container tests missed it. Renamed the
  local to `$modulesPlan`. Added a static AST guard test that fails if **any** local assignment
  target in `Publish-NodeApi` collides (case-insensitively) with one of its `[switch]`
  parameters (`Init`/`Plan`/`Apply`/`AutoApprove`/`AllowDirty`).

## [5.3.0] - 2026-07-02

### Added
- **Publish-DockerStack: despliegue de stacks Docker Compose a un servidor remoto vía SSH.**
  Contraparte de `Publish-NodeApi` para infraestructura contenedorizada, con la misma taxonomía
  `Init`/`Plan`/`Apply` + `-AutoApprove` (ADR 0002) y la misma disciplina de secretos
  (`stack.yaml` versionado sin secretos; `.env` gitignored que se copia al servidor como env-file
  del stack). Releases versionados en `/opt/stacks/<name>/releases/<v{version}+{sha}>` con symlink
  `current` para rollback. Tres modos de build: `server` (build en el servidor), `transfer`
  (build local + `docker save`/`load`, mismo artefacto sin registry) y `none`. Healthcheck por
  contenedor (`healthy`/`running`) o URL, y hooks `postDeploy` (p.ej. aplicar realm-as-code).
  Reutiliza los helpers de publicación existentes (SSH config, `Invoke-RemoteScript`,
  `Confirm-MacssChange`, `Get-BashScript`). Motivación: desplegar el stack de Keycloak (IAM) sin
  Terraform, en el mismo toolchain que ya se opera.

## [5.2.0] - 2026-07-02

### Added
- **Publish-NodeApi: no-build runtime for any Node API (ADR 0003).** The cmdlet no longer
  assumes TypeScript. `publish.yaml` gains `runtime.build` (default `true`) and
  `runtime.entrypoint` (default `dist/main.js` in build:true, `server.js` in build:false).
  With `build: false` the cmdlet skips `tsconfig.json`/`npm run build` and ships the project
  **source packaged from `git archive HEAD`** (subtree-aware, tracked files only) plus the
  production `node_modules`. Motivating case: deploy a plain-JavaScript Express API
  (portal) as immutable, versioned releases while migrating to TS — same cmdlet.
- **Release identity `v{version}+{shortSha}` + provenance.** Every deploy in a git repo is
  tagged with the short commit sha (so static `package.json` versions still yield unique
  releases), and a `RELEASE` file (name/version/release/sha/timestamp) is written into the
  release for server-side drift detection.
- **Clean-worktree guard for build:false.** `-Apply` refuses a dirty worktree (build:false
  ships from `HEAD`); override with the new **`-AllowDirty`** (tags the release `+dirty`).
- **`-Init` scaffolds by project type.** With no `tsconfig.json`, `-Init` writes
  `build: false` + `entrypoint: server.js` instead of failing.
- **Behavioral evidence:** new Docker container tests for the source install
  (`Install-NodeApiNoBuild.container.test.sh`) and a full end-to-end deploy
  (`PublishNodeApi.e2e.container.test.sh`: install → pm2 → live `/health` 200).

### Changed
- **Linux-native `node_modules` on Windows hosts (build:false).** The production
  `npm ci --omit=dev` runs inside **WSL** on Windows so native bindings (e.g. `oracledb`
  thick) match the Linux target; native on Linux hosts. Scoped to `build: false`; the
  TypeScript (`build: true`) build path is unchanged.
- **Release directory naming.** Deploys in a git repo now use `releases/v{version}+{sha}`
  (previously `releases/v{version}`). Rollback-by-symlink and healthchecks are unaffected.
- `Install-NodeApi.sh` validates the configured entrypoint (was hard-coded `dist/main.js`);
  backward-compatible via a generic `__*__` placeholder fallback.

## [5.1.1] - 2026-06-26

### Fixed
- **New-SshAccess on Windows PowerShell 5.1: empty passphrase no longer prompts.** `New-SshKeyPair` passed `-N ''` for an unattended key, but Windows PowerShell 5.1 silently drops empty-string arguments to native commands, so `ssh-keygen` received no value and **prompted for a passphrase** (and could hang). Fixed by routing the empty-passphrase case through `cmd.exe` (where `-N ""` survives) on PS 5.1; PowerShell 7 (Windows/Linux) is unchanged. Unblocks colleagues on stock Windows PowerShell provisioning a key with `New-SshAccess`.

## [5.1.0] - 2026-06-26

### Added
- **New-SshAccess / Remove-SshAccess: `-BootstrapIdentityFile`.** The install/revoke connection can now authenticate with an explicit private key (passed to ssh as `-i`), so the bootstrap works **without ssh-agent**. Motivating use case: **key rotation** — authenticate with the OLD key while installing the new one (New-SshAccess) and while revoking the old one (Remove-SshAccess). Backward compatible: when omitted, ssh falls back to its default auth (agent/password). Validated end-to-end by rotating a host from a shared key to a dedicated per-host key.

## [5.0.0] - 2026-06-25

### Changed
- **BREAKING — deployment cmdlet taxonomy (ADR 0002):** `Publish-NodeApi`, `Invoke-SqlPackage` and `Publish-FlutterWeb` now share a consistent `-Init` / `-Plan` / `-Apply` vocabulary (Terraform-like plan/apply). `-Apply` (was `-Publish`) renders the plan and asks for confirmation before applying; `-Plan` (was `-DeployReport`) is the dry-run. The old `-Publish` / `-DeployReport` names are kept as **deprecated aliases** (emit a warning) and will be removed in a future major.
- **BREAKING — confirmation by default:** `-Apply` (and `Invoke-SqlPackage -Import`) now require confirmation. Unattended/CI callers must pass **`-AutoApprove`** (a conscious opt-in for non-interactive use). In a non-interactive shell without `-AutoApprove`, the cmdlet **fails with a clear, actionable error** instead of hanging on `Read-Host` (the previous `Invoke-SqlPackage` behavior) or applying silently (the previous `Publish-NodeApi` behavior). Implemented once in the shared `Confirm-MacssChange` helper; covered by Pester and a real non-interactive **container** behavioral test. See [ADR 0002](docs/adr/0002-publish-lifecycle-taxonomy.md).
- **Migration:** rename `-Publish`→`-Apply` and `-DeployReport`→`-Plan` (the aliases still work for now), and add `-AutoApprove` to any scripted/CI deploys.

## [4.0.0] - 2026-06-23

### Changed
- **BREAKING (Publish-NodeApi):** file installation no longer uses `sudo` by default. The rootless model is now the default — the deploy user is expected to own `REMOTE_ROOT/<name>` (e.g. a service account such as `svc-galeria` owning `/opt/app/<name>`), so no elevation is needed. To deploy into a directory the user does not own, opt in explicitly with `runtime.useSudo: true` in `publish.yaml`. `Install-NodeApi.sh` skips the `chown` in rootless mode (files are already owned by the deploy user). **Migration:** deployments that relied on the previous implicit `sudo` must add `useSudo: true`.

## [3.3.3] - 2026-06-23

### Fixed
- Windows PowerShell 5.1 compatibility (the manifest declares `PowerShellVersion = '5.1'`, but the module failed to parse there). Replaced the PS7-only null-coalescing operator (`??`) in `Read-SSHConfig` with a 5.1-compatible expression, and re-saved all `.ps1` files as UTF-8 **with BOM** so 5.1 reads non-ASCII characters (accents, em-dashes) correctly instead of producing string-terminator parse errors. Verified by importing the module under Windows PowerShell 5.1.

## [3.3.2] - 2026-06-23

### Fixed
- New-SshAccess / Remove-SshAccess: the remote exit code is now read from `$LASTEXITCODE` instead of capturing `Invoke-RemoteBash`'s pipeline output, which previously mixed remote stdout into the exit value and could turn a success into a spurious failure (or a garbled error message). Added milestone logging (`[scp]` / `[ssh]`) and a notice that the service-account bootstrap (`-Sudo`) may prompt for the password up to three times (scp, ssh, sudo); the remote `sudo` prompt now renders live. Validated end-to-end by dogfooding `svc-galeria` provisioning on a real VM.

## [3.3.1] - 2026-06-22

### Fixed
- New-SshAccess / Remove-SshAccess: the service-account path (`-Sudo`) now allocates a pseudo-tty (`ssh -tt`) so the remote `sudo` can prompt for its password over an otherwise non-interactive SSH session. Without it the install/revoke failed with "sudo: no tty present". `Invoke-RemoteBash` gained a `-Tty` switch.

## [3.3.0] - 2026-06-22

### Added
- New-SshAccess / Remove-SshAccess: cross-platform (Windows/Linux) cmdlets to manage key-based SSH access. `New-SshAccess` generates (or reuses, via `-KeyPath`) a key pair, installs the public key into the target's `authorized_keys` (with `-BootstrapUser`/`-Sudo` for service accounts), registers a `~/.ssh/config` Host alias, and verifies login. `Remove-SshAccess` revokes a key by base64 blob (`-PublicKey`) or SHA256 fingerprint (`-Fingerprint`), with backup, atomic write and a lockout guard; `-RemoveLocal` also cleans the local key and config alias. Fills the gap left by the absence of `ssh-copy-id` on Windows.

## [3.2.0] - 2026-06-22

### Added
- Publish-NodeApi: optional `ecosystem.config.js` support for the pm2 process manager. When the project root contains an `ecosystem.config.js`, it is packaged into the release and the pm2 path deploys it with `pm2 startOrReload <file> --update-env` followed by `pm2 save` (declarative, config-as-code, supports multiple processes). When the file is absent, the previous single-process behavior (`pm2 start dist/main.js --name <name>`) is preserved. Backward compatible.

## [3.1.1] - 2026-06-13

### Added
- Invoke-SqlPackage: SqlCmd variables from `.env`. Any variable prefixed `SQLVAR_` is passed to SqlPackage as `/v:<name>=<value>` for Publish/DeployReport/Script (e.g. `SQLVAR_ArchivosApiLoginPassword` -> `/v:ArchivosApiLoginPassword=...`). Enables injecting secrets (such as login passwords declared in the dacpac model) at deploy time without committing them to the repo. Backward compatible: projects without `SQLVAR_*` variables are unaffected.

## [3.1.0] - 2026-06-11

### Added
- Publish-NodeApi: the healthcheck now respects the API basePath. Resolution precedence: `"modularApi": { "basePath": "..." }` in package.json (modular_api ecosystem convention, single source of truth) > `api.basePath` in publish.yaml (explicit override) > root (`/health`, backward compatible). The banner and DeployReport show the resolved BasePath.
- New shared helpers in PublishHelpers: `Format-ApiBasePath`, `Resolve-ApiBasePath`, and `Resolve-PublishConfigPath`, with Pester coverage (PublishConfigHelpers.Tests.ps1).

### Changed
- Renamed the deployment config file from `deploy.yaml` to `publish.yaml` for coherence with the Publish-* cmdlets. `-Init` now generates `publish.yaml`; `Publish-NodeApi`, `Publish-FlutterWeb`, `Get-RepoInfo`, `Test-RepoHealth`, and `New-DeployWorkflow` accept the legacy `deploy.yaml` name with a deprecation notice.

## [3.0.0] - 2026-05-19

### Changed
- Renamed the published module to macss-devops.
- Moved the publishable entrypoint to code/powershell/macss-devops.psd1.
- Added GitHub Actions publication on pushes to main when code/powershell changes and the version is newer than PSGallery.
- Added a Pester alert for PSGallery API key expiry metadata.

### Fixed
- Made Install-PSDevOpsSkill resolve SKILL.md from the package root first and from the repository root as a local-development fallback.
