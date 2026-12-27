# ADR 0027: -ShowReleases y -RollbackTo en Publish-NodeApi

**Estado:** Aceptado (2026-12-26)

**Relacionada con:** ADR 0026 (el flujo común de `-ShowReleases` y `-RollbackTo`), ADR 0005
(ecosystem de pm2 como datos), ADR 0014 (`runtime.sharedPaths`), issue #79 y #83 (contrato del
`.env` y puerto sin valor por omisión), issue #110 (pm2 guarda la ruta resuelta del release).

## Contexto

ADR 0026 define el flujo común y deja a cada cmdlet "qué archivos hacen completo un release, qué
hay que reiniciar y cómo se verifica". En `Publish-StaticWeb` eso es poco: no hay proceso. En una
API Node mover `current` no basta. El proceso sigue corriendo desde el release anterior hasta que
se reinicia, y pm2 guarda la ruta ya resuelta del release (#110): un `pm2 restart` vuelve a
arrancar el código viejo aunque `current` apunte al nuevo. Un healthcheck en verde tampoco prueba
nada si el proceso que responde es el del release anterior; eso pasó en un incidente real.

Además, en una API vuelven cosas que no son código (el `.env` del release, su ecosystem) y otras
no vuelven (la base de datos, `shared/`). Quien ejecuta el rollback tiene que verlo en el plan
antes de confirmar.

Estas decisiones son propias de las APIs con proceso, y `Publish-DartApi` las va a reusar. Por
eso van en un registro aparte y no en una sección más de ADR 0026, que queda como el flujo común.

## Decisión

1. **Qué vuelve.** El código del release, su copia del `.env` y su `ecosystem.config.json`,
   porque viven dentro de `releases/<release>`. **No vuelven**, y el plan lo dice: la base de
   datos (aviso: si el release activo aplicó migraciones, el destino tiene que funcionar con ese
   esquema), `shared/` (incluido un `.env` compartido) y la versión de Node del servidor.
2. **Release completo.** Tiene un `RELEASE` que declara ese release (`release=<nombre>`) y el
   `runtime.entrypoint` de `publish.yaml`. La versión y la fecha de despliegue que muestra
   `-ShowReleases` salen del `RELEASE` cuando no hay historial; esa fecha no lleva `*`, porque no
   es la de la carpeta.
3. **El plan muestra**, además de las filas comunes:
   - de dónde sale la configuración, según a dónde resuelve el `.env` de cada release:
     - un archivo, o un enlace a un archivo del propio release: es el `.env` de ese release, vuelve
       con él y se comparan sus claves como las de cualquier otro;
     - un enlace que resuelve dentro de `shared/` de la app: es `shared/.env`, no cambia con el
       rollback y, si los dos releases lo usan, no se comparan claves;
     - un enlace a otro sitio: el plan lo avisa con la ruta a la que resuelve, dice que ese
       archivo no vuelve con el rollback y compara sus claves. Es un aviso y no un bloqueante:
       lo eligió quien opera el servidor, el módulo no lo administra y no tiene cómo saber si es
       el correcto; el plan lo hace visible antes de confirmar, y el healthcheck y el chequeo de
       procesos siguen verificando lo que de verdad arranca. Si el archivo no declara `PORT`, el
       bloqueante del punto 4 nombra la ruta;
   - las claves del `.env` que solo tiene el release activo y las que solo tiene el destino,
     **por nombre**. Ningún valor sale del servidor: el sondeo solo lee nombres y `PORT`;
   - `PORT` del activo y del destino. Un cambio es un aviso: nginx sigue apuntando al puerto
     actual.
4. **Bloqueantes propios:** el destino no tiene `RELEASE` o no lo declara, le falta el
   entrypoint, o no declara `PORT` en su `.env` (o en `shared/.env`, si de ahí sale su
   configuración). El rollback nunca supone un puerto: verificar uno adivinado daría un falso
   verde o un falso rojo. El despliegue todavía lo supone (8080) cuando el `.env` no trae
   `PORT`; quitar todos los valores implícitos del módulo se sigue en el issue #167.

   El servidor lo confirma antes de mover `current` (ADR 0026 §6): bajo el bloqueo,
   `Switch-Release.sh` exige que el `.env` del destino declare `PORT` y que sea el mismo con el
   que el plan lo va a verificar. Si falta o cambió desde el plan, no mueve `current` ni escribe
   el historial. La vuelta automática no lleva esa condición: vuelve al release que estaba
   corriendo, y su verificación usa el puerto de ese release.
5. **Reinicio.** Por el mismo camino que el despliegue: `Manage-NodeProcess.sh` con los mismos
   valores, armado por la misma función (`New-NodeProcessScript`). Con pm2, `delete` + `start`
   desde `current` + `save` (con el ecosystem, si el release lo trae); con systemd, `restart` de
   la unidad. Así no aparece la trampa de #110.
6. **Verificación**, las dos cosas:
   - el healthcheck en el `PORT` del destino, con `health.retries`, `health.interval` y el
     `basePath`, el mismo script y los mismos valores que el despliegue (`New-NodeHealthcheck`);
   - que cada proceso de la app corre desde `releases/<destino>`, con **tres** comprobaciones que
     se tienen que cumplir a la vez:
     - su directorio de trabajo: el `realpath` de `/proc/<pid>/cwd`, que se resolvió al arrancar;
     - el script que ejecuta, resuelto: en pm2, `pm_exec_path`; en systemd, `/proc/<pid>/exe` si
       es un binario nativo de la app (como el de `Publish-DartApi`) y, si no, el primer
       argumento de la línea de comando que no es una opción de node (ni el valor de una), porque
       la unidad que escribe `Manage-NodeProcess.sh` en cada reinicio es
       `ExecStart=<node> <entrypoint>`. Si ese archivo no existe, el script no se pudo leer;
     - su arranque: las opciones del intérprete (en pm2, `node_args` e `interpreter_args` de
       `pm2_env`, porque en modo cluster pm2 reescribe la línea de comando del proceso; en
       systemd, las de la línea de comando del `MainPID`), las de `NODE_OPTIONS` del entorno con
       que arrancó el proceso (`/proc/<pid>/environ`) y los argumentos del script. Dos reglas:
       - **código que no sale de un archivo:** con `--eval`, `-e`, `--print`, `-p`, `-pe`,
         `--run`, `-i`/`--interactive`, el script `-` (la entrada estándar), o un `-r`/
         `--require`/`--import`/`--loader`/`--experimental-loader` cuyo valor es una URL que no
         es `file:` ni `node:` (`data:`, `http:`), el arranque no se puede verificar. Se
         rechaza; no se intenta entender qué hace ese código. Un ecosystem con
         `interpreter_args: ["--eval", "require('/opt/app/demo/releases/<otro>/...')"]` mantiene
         el directorio y `pm_exec_path` en el destino y corre el código de otro release;
       - **rutas de otro release:** cada argumento, y el valor de cada `clave=valor`
         (`--require=./x.js`, `config=...`), se resuelve como ruta con `realpath`: tal cual si es
         absoluta, relativa al directorio del proceso si no, y sin `file://`. Una que cae bajo
         `releases/` en un release que no es el destino es un fallo. Las de fuera de `releases/`
         no lo son: el módulo no las administra.

       Del servidor no sale ningún valor de esas opciones y argumentos: solo el nombre de la
       opción y las rutas bajo `releases/`. Lo que esto no ve: la resolución de módulos de node
       (un nombre suelto como `dotenv/config` sale de `node_modules` del directorio, que ya se
       comprueba, pero un paquete de `node_modules` enlazado a otro release no se ve), lo que el
       código carga en tiempo de ejecución y el interior de un script envoltorio (un `.sh` que
       arranca node). Las opciones de código se buscan con los nombres de node, sea cual sea el
       intérprete. En systemd, una opción de node que lleva su valor en el argumento siguiente y
       que el sondeo no conoce hace que ese valor se tome por el script: si no existe, es un
       fallo, no un falso verde.

     Todo se lee del proceso vivo y no de la unidad ni del ecosystem: es lo que de verdad corre.
     Los procesos son los de pm2 cuyo `cwd` o script está bajo `/opt/app/<name>`, o el `MainPID`
     de la unidad de systemd. Un proceso que corre desde otro release, que está detenido, que
     corre desde fuera de `releases/`, cuyo script viene de otro release o de fuera de
     `releases/` (un ecosystem con `cwd` en `current` y el `script` fijado a
     `releases/<otro>/...`), que arranca con código que no sale de un archivo, con un argumento
     que apunta a otro release, o que no se puede leer es un fallo, aunque el healthcheck esté en
     verde: el error nombra el proceso y el release del que viene su script, la opción o la ruta,
     y sigue la vuelta automática. Una ruta de script que pasa por `current` se resuelve al
     sondear y no al arrancar; lo que ata el proceso a su arranque es el directorio, que ya se
     comprueba.

     Lo que dice el sondeo solo cuenta si llegó completo: termina con 0 y su última línea es la
     marca `PROBE:end`. Un código distinto de 0 (255 es ssh que no conectó o se cortó) o una
     salida sin la marca es un fallo, y sigue la vuelta automática: a una lista cortada le puede
     faltar justo el proceso que corre desde otro release. El error dice el código, no lo que
     respondió el servidor.
7. **Si no verifica**, `current` vuelve al release en que estaba (acción `revert`), se reinicia
   por el mismo camino y se verifica de nuevo. El error dice por qué falló el destino y si el
   release de origen quedó corriendo y verificado. Si la vuelta tampoco verifica, o no se pudo
   mover `current`, el error dice en qué estado quedó y da los comandos manuales (el symlink y el
   reinicio).
8. **El despliegue también.** `Publish-NodeApi -Apply` toma el mismo `flock`, mueve `current` en
   un solo `rename(2)` (antes era `ln -sfn` directo), se niega si `current` existe y no es un
   symlink, y agrega la línea `deploy` al historial. Con `useSudo: true`, `.macss` se crea con
   sudo y queda del usuario de despliegue, para que el historial y el bloqueo no necesiten sudo.
   El enlace de `current` no: vive en la carpeta de la app. Si se desplegó con `useSudo: true` y
   esa carpeta es de root, un rollback posterior sin sudo (con `useSudo` quitado de
   `publish.yaml`) toma el bloqueo pero falla al crear el enlace temporal junto a `current`, y
   `current` queda como estaba. Para volver atrás sin sudo, la carpeta de la app tiene que ser
   del usuario de despliegue.
   `Publish-DartApi` usa el mismo `Install-NodeApi.sh`, así que también deja historial y toma el
   bloqueo; su `-RollbackTo` queda para otra PR.

## Implementación

- El flujo común de ADR 0026 (sondeo, plan, confirmación, cambio de `current`, verificación,
  vuelta) es `Invoke-ReleaseCommand`, en `ReleaseHelpers.ps1`. Cada cmdlet le pasa lo suyo como
  bloques: las filas extra del plan, la verificación después del cambio, la de después de la
  vuelta (Node reinicia y verifica; static no tiene nada que reiniciar) y el comando manual.
- Los scripts del servidor son genéricos (`List-Releases.sh`, `Switch-Release.sh`, sobre la
  carpeta de la app). `Get-ReleaseScript -Kind` antepone `Release-Lib.sh` y el chequeo del tipo
  (`ReleaseCheck-StaticWeb.sh`, `ReleaseCheck-NodeApi.sh`), que define `macss_release_check` (qué
  hace completo un release y su versión) y, en Node, `macss_release_details` (configuración,
  nombres de claves, puerto, ecosystem). Todo sale en un solo sondeo.
- `Test-NodeProcessRelease.sh` informa, por cada proceso de la app, el release de su directorio,
  el de su script, la opción de arranque que impide verificarlo (si hay una) y las rutas de sus
  argumentos que caen en otro release, y termina con `PROBE:end` (lo escribe un trap de `EXIT`
  solo si sale con 0). `ConvertTo-NodeProcessCheck` exige primero que el sondeo haya salido con 0
  y con la marca: lo corre `Invoke-RemoteScriptCapture -WithExitCode`, que devuelve también el
  código de ssh (sin esa opción, los demás sondeos reciben solo las líneas, como antes). Después
  exige que el directorio y el script sean el destino, que no haya esa opción y que ninguna ruta
  sea de otro release.
- `Switch-Release.sh` informa a qué apunta `current` en toda salida con error (`CURRENT:` con el
  release, `notlink`, `none` o `unreadable`) con un trap de `EXIT` que va antes del bloqueo;
  `Invoke-ReleaseCommand` lo usa tanto al ir como al volver.
- El `PORT` que vio el plan viaja a `Switch-Release.sh` como `__EXPECTED_PORT__`: lo devuelve
  el bloque del plan (`SwitchPlaceholders`) e `Invoke-ReleaseCommand` lo pasa solo al cambio
  hacia el destino. `macss_release_check` lo exige cuando está.

## Consecuencias

- Un rollback de una API reinicia el proceso y prueba que el código que responde es el del
  destino, no solo que algo responde.
- El bloqueo cubre el cambio de `current`; el reinicio y la verificación van en conexiones
  aparte, como en el despliegue (instalar y reiniciar también son dos scripts). Una operación que
  empiece en ese intervalo ve el `current` nuevo.
- Un proceso de pm2 de la app que el ecosystem del destino ya no declara (un worker que se quitó)
  no se borra solo: el rollback falla, nombra el proceso y vuelve. Hay que borrarlo a mano y
  repetir.
- Los releases que desplegaron versiones anteriores del módulo ya tienen `RELEASE` (ADR 0003),
  así que sirven de destino; `previous` queda sin definir hasta el próximo despliegue o rollback.
