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
nada si el proceso que responde es el del release anterior; eso pasó en un incidente real. Mirar
el proceso desde fuera tampoco alcanza: node tiene demasiadas formas de cargar código de otro
sitio (opciones, `NODE_OPTIONS`, el entorno del daemon de pm2, envoltorios) para reconocerlas
todas. Lo que sí prueba qué código generó la respuesta es que la respuesta lo diga.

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
       el correcto; el plan lo hace visible antes de confirmar, y la verificación del punto 6
       corre igual después del cambio. Si el archivo no declara `PORT`, el bloqueante del punto 4
       nombra la ruta;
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
6. **Verificación.** Qué prueba depende de `health.releaseField` en `publish.yaml`.
   - **El healthcheck** en el `PORT` del destino, con `health.retries`, `health.interval` y el
     `basePath`: el mismo script, los mismos valores y la misma función que el despliegue
     (`Invoke-NodeHealthcheck`). Cada intento es un GET directo a `127.0.0.1:<PORT>`, sin proxy
     aunque el entorno del usuario de despliegue tenga `http_proxy` o `ALL_PROXY`, y tiene un
     tope de 10 s (5 s para conectar). Pasa solo una respuesta completa con un código 2xx; no
     sigue redirecciones. Un intento que no conecta, que no responde a tiempo (una app que
     acepta la conexión y se queda esperando, por ejemplo, a la base de datos) o que responde
     otro código (un 3xx también) es un intento fallido: se reintenta, y el mensaje dice el
     motivo o el código recibido. Así el healthcheck termina siempre: dura a lo sumo
     `retries` × 10 s + (`retries` − 1) × `interval`, y si falla sigue la vuelta del punto 7.
     La identidad que se verifica es la de quien responde esa petición HTTP; la regla del
     puerto de más abajo mira los sockets que escuchan en `PORT`, no el camino de la petición.
   - **Con `health.releaseField`** (el nombre de un campo del JSON del healthcheck, por ejemplo
     `release`), la respuesta tiene que ser un objeto JSON con ese campo igual al release
     esperado: el destino en el rollback, el release nuevo en el despliegue y el de origen en la
     vuelta automática. La app lee ese valor del `RELEASE` de su propio directorio de código,
     relativo a su propio archivo (`__dirname`, `import.meta.url`), nunca del directorio de
     trabajo ni de una variable de entorno. Si el código que atiende HTTP es otro (de otro
     release, cargado por una opción de node, por `NODE_OPTIONS`, por un envoltorio, o un
     proceso ajeno en el puerto), responde otro release, o ninguno. **Esto es lo que prueba que
     la respuesta del healthcheck la generó el código del destino.** No prueba más que eso: no
     ve código de otro release que corre en el mismo proceso sin cambiar la respuesta, ni otra
     app que comparte el puerto y no recibió esa petición (los límites, más abajo). Un valor
     distinto, un campo que falta o una respuesta que no es un objeto JSON es un fallo; el error
     dice el valor esperado y el recibido (los nombres de release no son secretos; el recibido va
     saneado y cortado). Un release cuya app todavía no exponía el campo no sirve de destino con
     la clave (ver Consecuencias).
   - **Sin `health.releaseField`** basta que el healthcheck responda 2xx, y el plan lo avisa en
     la fila `Identidad`: la verificación solo detecta fallas operativas comunes y no prueba qué
     código responde.
   - **En los dos casos**, después del healthcheck, un sondeo de los procesos detecta las fallas
     operativas comunes:
     - **un proceso que no se reinició o corre desde otro release:** su directorio de trabajo (el
       `realpath` de `/proc/<pid>/cwd`, que se resolvió al arrancar) y su script, resuelto,
       tienen que estar en `releases/<destino>`. El script es, en pm2, `pm_exec_path`; en
       systemd, `/proc/<pid>/exe` si es un binario nativo de la app (como el de
       `Publish-DartApi`) y, si no, el primer argumento de la línea de comando que no es una
       opción de node ni el valor de una, porque la unidad que escribe `Manage-NodeProcess.sh` es
       `ExecStart=<node> <entrypoint>`. Si ese archivo no existe, el script no se pudo leer;
     - **un arranque con código en línea:** `--eval`, `-e`, `--print`, `-p`, `-pe`, `--run`,
       `-i`/`--interactive` o el script `-` (la entrada estándar), con `_` por `-` en el nombre
       como lo acepta node. Ese código no sale de un archivo del release; se rechaza sin intentar
       entender qué hace. En pm2 se buscan en `node_args` e `interpreter_args` del registro de
       pm2 (en modo cluster pm2 reescribe la línea de comando del proceso); en systemd, en la
       línea de comando del `MainPID`;
     - **otro proceso en el puerto:** el socket que escucha en `PORT` (de `/proc/net/tcp` y
       `tcp6`, y el inodo en los `fd` de `/proc/<pid>`, sin instalar nada) tiene que ser de los
       procesos verificados. Con systemd, el `MainPID` o un descendiente suyo. Con pm2 en modo
       fork, uno de los procesos de la app. Con pm2 en modo cluster escucha el daemon de pm2, y
       se acepta solo si algún proceso de la app corre en modo cluster (y todos pasaron lo
       anterior). Si no se puede saber de quién es el socket (por ejemplo, de un proceso de otro
       usuario), o nadie escucha, es un fallo.

     Los procesos son, en systemd, el `MainPID` de la unidad; en pm2, los que tienen su `cwd` o
     su script, resueltos con `realpath`, bajo la carpeta de la app, y los que llevan un nombre
     que declara el ecosystem de `current` (por omisión, el nombre de la app). Un alias como
     `/srv/demo-r2 -> releases/r2` no esconde un proceso, y uno con el nombre de la app que corre
     desde otro sitio es un fallo. El directorio y el socket del puerto se leen del proceso vivo;
     en pm2, el script y las opciones salen de su registro (`pm_exec_path`, `node_args`,
     `interpreter_args`).

     Un proceso que corre desde otro release, que está detenido, que corre desde fuera de
     `releases/`, cuyo script viene de otro release o de fuera (un ecosystem con `cwd` en
     `current` y el `script` fijado a `releases/<otro>/...`), que arranca con código en línea o
     que no se puede leer es un fallo, aunque el healthcheck esté en verde. También lo es un
     puerto que atiende otro proceso. El error nombra el proceso y el release, la opción o el
     pid que escucha, y sigue la vuelta automática. Una ruta de script que pasa por `current` se
     resuelve al sondear y no al arrancar; lo que ata el proceso a su arranque es el directorio,
     que ya se comprueba.

     El sondeo **no** analiza las opciones que cargan código de un archivo (`-r`, `--require`,
     `--import`, `--loader`, `--env-file` y sus grafías), sus valores, los argumentos del script
     ni `NODE_OPTIONS` y el resto del entorno. Una lista de formas prohibidas no converge: node
     resuelve rutas léxicamente, acepta cualquier URL `file:` válida (con `%2B`, con `localhost`),
     `_` por `-`, `NODE_OPTIONS` desde `--env-file`, y el daemon de pm2 agrega
     `PM2_NODE_OPTIONS`. Sin `health.releaseField`, la configuración de arranque de quien opera
     el servidor se trata como confiable; con él, lo que cuenta es qué responde.
   - **Límites conocidos:**
     - solo se prueba el código que atiende HTTP en `PORT`. Un worker que no sirve HTTP se
       comprueba solo por su directorio y su script;
     - código de otro release que corre en el mismo proceso sin cambiar lo que responde el
       healthcheck (una precarga o un loader con efectos laterales), o que se carga después, en
       tiempo de ejecución, no se ve;
     - el campo lo lee un archivo de la app: una dependencia o un archivo que se resuelve fuera
       del release (`NODE_PATH`, un `node_modules` o un paquete enlazado a otro release, el
       archivo de una opción como `--openssl-config`) no se ve;
     - sin `health.releaseField`, además: lo que hace un envoltorio (un `.sh` o un
       `interpreter` que arranca node, `bash -c`), el entorno del daemon de pm2
       (`PM2_NODE_OPTIONS`), un argumento de `node_args` que node toma como su script, y
       cualquier opción o variable que cargue código de otro release (`-r`, `--import`,
       `--loader`, `--env-file`, `NODE_OPTIONS`, también desde el `.env`);
     - en pm2 modo cluster el daemon escucha por todas sus apps en modo cluster: otra app del
       mismo daemon en el mismo puerto no se distingue por el socket. Tampoco la distingue
       `health.releaseField` de forma fiable: el healthcheck hace una sola petición y el daemon
       reparte las conexiones entre los workers de las dos apps, así que solo se detecta si esa
       petición cae en la otra app;
     - una regla de NAT de root (iptables) que lleva las peticiones a `127.0.0.1:<PORT>` a otro
       socket no se ve: el healthcheck verifica a quien le responde, y el sondeo ve que en
       `PORT` escucha la app. Necesita root en el servidor.

     Lo que dice el sondeo solo cuenta si llegó completo: termina con 0 y su salida trae la
     marca `PROBE:end`, que escribe el trap de `EXIT` del script solo cuando sale con 0. Se
     exigen las dos cosas juntas, y no que la marca sea la última línea: la salida llega por ssh
     con stderr mezclado, y el orden entre stdout y stderr no está garantizado. Un código
     distinto de 0 (255 es ssh que no conectó o se cortó) o una salida sin la marca es un fallo,
     y sigue la vuelta automática: a una lista cortada le puede faltar justo el proceso que corre
     desde otro release. El error dice el código, no lo que respondió el servidor.
7. **Si no verifica**, `current` vuelve al release en que estaba (acción `revert`), se reinicia
   por el mismo camino y se verifica de nuevo. El error dice por qué falló el destino y si el
   release de origen quedó corriendo y verificado. Si la vuelta tampoco verifica, o no se pudo
   mover `current`, el error dice en qué estado quedó y da los comandos manuales (el symlink y el
   reinicio).
8. **El despliegue también.** `Publish-NodeApi -Apply` toma el mismo `flock`, mueve `current` en
   un solo `rename(2)` (antes era `ln -sfn` directo), se niega si `current` existe y no es un
   symlink, y agrega la línea `deploy` al historial. Usa el mismo healthcheck del punto 6: con
   `health.releaseField` tiene que responder el release recién instalado (el resumen lo dice en
   la fila `Identidad` y avisa si falta la clave). El sondeo de procesos es solo del rollback.
   Con `useSudo: true`, `.macss` se crea con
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
- `Invoke-NodeHealthcheck` es el healthcheck del despliegue y del rollback. `Healthcheck.sh`
  (el mismo de `Publish-DartApi`) llama a curl con `--noproxy '*'`, `--connect-timeout 5` y
  `--max-time 10` (`__TIMEOUT__` cambia el tope; nadie lo cambia hoy), lee el código con
  `-w '%{http_code}'` y pasa solo con 2xx y curl en 0. Con
  `health.releaseField` (lo valida `Resolve-NodeHealthReleaseField`: un nombre de campo simple),
  `Healthcheck.sh` devuelve la respuesta en base64 (`HEALTH:body:`, hasta 64 KiB) y
  `ConvertTo-NodeHealthCheck` la compara en PowerShell: el servidor no necesita node ni jq, y
  `Publish-DartApi` puede usar lo mismo. `Get-NodeReleaseIdentityRow` arma la fila `Identidad`
  de los dos planes.
- `Test-NodeProcessRelease.sh` informa, por cada proceso de la app, el release de su directorio,
  el de su script, la opción de código en línea con que arrancó (si hay una) y su modo de pm2,
  y después quién escucha en el puerto (`LISTEN:` con el pid y su papel: de la app, el daemon de
  pm2, un hijo de la app u otro). Termina con `PROBE:end` (lo escribe un trap de `EXIT` solo si
  sale con 0). `ConvertTo-NodeProcessCheck` exige primero que el sondeo haya salido con 0 y con
  la marca: lo corre `Invoke-RemoteScriptCapture -WithExitCode`, que devuelve también el código
  de ssh (sin esa opción, los demás sondeos reciben solo las líneas, como antes). Después exige
  que el directorio y el script sean el destino, que no haya esa opción y que el puerto lo
  atienda uno de ellos.
- `Switch-Release.sh` informa a qué apunta `current` en toda salida con error (`CURRENT:` con el
  release, `notlink`, `none` o `unreadable`) con un trap de `EXIT` que va antes del bloqueo;
  `Invoke-ReleaseCommand` lo usa tanto al ir como al volver.
- El `PORT` que vio el plan viaja a `Switch-Release.sh` como `__EXPECTED_PORT__`: lo devuelve
  el bloque del plan (`SwitchPlaceholders`) e `Invoke-ReleaseCommand` lo pasa solo al cambio
  hacia el destino. `macss_release_check` lo exige cuando está.

## Consecuencias

- Con `health.releaseField`, un rollback (y un despliegue) de una API reinicia el proceso y
  prueba que la respuesta del healthcheck la generó el código del release esperado, no solo que
  algo responde. Sin él, detecta las fallas operativas comunes del punto 6 y el plan avisa que
  no prueba qué código responde. La app tiene que exponer el campo; hacerlo obligatorio se
  sigue en #167.
- El sondeo de procesos es corto y no crece con cada forma nueva de cargar código: lo que no
  cubre está en los límites del punto 6.
- El bloqueo cubre el cambio de `current`; el reinicio y la verificación van en conexiones
  aparte, como en el despliegue (instalar y reiniciar también son dos scripts). Una operación que
  empiece en ese intervalo ve el `current` nuevo.
- Un proceso de pm2 de la app que el ecosystem del destino ya no declara (un worker que se quitó)
  no se borra solo: el rollback falla, nombra el proceso y vuelve. Hay que borrarlo a mano y
  repetir.
- Los releases que desplegaron versiones anteriores del módulo ya tienen `RELEASE` (ADR 0003),
  así que están completos; `previous` queda sin definir hasta el próximo despliegue o rollback.
  Sin `health.releaseField` sirven de destino. Con la clave, solo los releases cuya app ya
  expone el campo: uno desplegado antes de agregarlo responde sin él, y el rollback falla por
  identidad y vuelve. Para volver a uno de esos hay que quitar `health.releaseField` de
  `publish.yaml` para ese rollback y aceptar el aviso de la fila `Identidad`.
