# ADR 0031: Publish-NodeApi arma el artefacto de build:true en una copia temporal del commit, en Linux

**Estado:** Propuesto (2026-12-29)

**Relacionada con:** ADR 0003 (§3 dejó build:true fuera del armado en Linux), issue #189, issue #191
(workspaces de pnpm, que extiende este mismo camino).

## Contexto

Con `runtime.build: true`, `Publish-NodeApi -Apply` corría `npm ci`, `npm run build` y
`npm ci --omit=dev` en la carpeta del proyecto. Eso tenía cuatro problemas:

- **Rompía el entorno local.** `npm ci` borra `node_modules` antes de instalar. Con `npm run dev`
  corriendo, Windows no deja borrar un `.node` abierto: `npm ci` fallaba con `EPERM`, después de
  haber borrado casi todo `node_modules` (sin `.bin`), y el servidor de desarrollo dejaba de
  responder.
- **Aunque terminara bien, dejaba la carpeta sin las devDependencies**, por el `npm ci --omit=dev`
  final.
- **Los módulos nativos salían compilados para Windows.** El paquete llevaba el `node_modules` del
  equipo, y un `.node` de Windows no carga en el servidor Linux. ADR 0003 §3 ya lo había señalado
  y lo había dejado para después.
- **El artefacto no salía del commit que nombra el release.** El release es `v{version}+{sha}`, pero
  se compilaba el árbol de trabajo, con lo que tuviera sin commitear. Sin repositorio git,
  build:true desplegaba igual, como `v{version}`.

build:false ya resolvía todo esto: arma el artefacto con `git archive` de HEAD y
`Build-NodeApiPackage.sh`, en un directorio temporal de Linux (WSL en Windows).

## Decisión

1. **build:true usa el mismo camino que build:false.** `Export-GitSubtreeTar` saca el subárbol del
   componente en HEAD, sin conversión de fines de línea (`git -c core.autocrlf=false -c
   core.eol=lf archive`: con `core.autocrlf=true`, el valor habitual en Windows, `git archive`
   entregaba CRLF y un `bash scripts/build.sh` fallaba en Linux), y `Build-NodeApiPackage.sh` lo desempaqueta en `mktemp -d`, en el sistema de
   archivos de Linux: en Windows, dentro de WSL (no en `/mnt/c`); en Linux, en el temporal del
   equipo. Si el temporal resulta estar en `/mnt/...`, el script falla. Con `MODE=build` corre ahí
   `npm ci --include=dev`, `npm run build`, comprueba el entrypoint y corre `npm ci --omit=dev`, así
   que los módulos nativos se compilan para Linux. El paquete lleva la carpeta del entrypoint
   (`dist/main.js` → `dist/`), `node_modules` de producción, `package.json` y el ecosystem de pm2
   si está versionado (`ecosystem.config.json`, `.cjs` o `.js`, los nombres que busca
   `Manage-NodeProcess.sh`; build:false lleva el árbol entero). La carpeta del proyecto solo se lee.
2. **WSL y no un contenedor de Docker.** Un contenedor permitiría fijar la versión de Node del
   build, pero agregaría Docker como requisito en el equipo y en los runners, y un segundo mecanismo
   al lado del de build:false. WSL ya es requisito de build:false en Windows, y en Linux no hace
   falta nada. El costo: la versión de Node de WSL puede no ser la del servidor, y un módulo nativo
   que no usa N-API queda atado al ABI del major con que se compiló. Eso ya pasaba con build:false.
   Lo cubre la decisión 7. Si hace falta fijar la versión del build, se puede agregar un contenedor
   como otra estrategia de `Get-ProdModulesPlan`. macOS no sirve como entorno de build: `npm ci`
   compilaría los módulos nativos para macOS. El plan lo muestra como bloqueante y `-Apply` se
   niega; el lugar del build lo resuelve un solo helper, `Get-NodeApiBuildEnvironment`.
3. **Árbol limpio en los dos modos, con el mismo `-AllowDirty`.** Con cambios sin commitear en el
   subárbol del componente, `-Apply` se niega, porque esos cambios no irían en el release.
   `-AllowDirty` despliega HEAD sin ellos y marca el release `-dirty`. Es lo que la implementación
   de build:false ya hacía, aunque ADR 0003 §4 y el aviso decían que empaquetaba el árbol de
   trabajo: ahora el texto dice lo que pasa. Sin repositorio git, build:true también falla. Lo
   resuelve `Resolve-ReleaseIdentity -FromHead`, el mismo criterio que usan Publish-StaticWeb y
   Publish-DartApi, con los mensajes de quien arma desde HEAD. `-Plan` lo usa sin fallar
   (`-Lenient`): con el árbol sucio marca el release `-dirty` y lo avisa, y sin repositorio git
   muestra un bloqueante.
4. **Chequeos antes de escribir el tarball**, en los dos modos: el entrypoint tiene que estar en el
   paquete, y cada `*.node` que Linux cargaría tiene que ser ELF.
   - Un binario cuya carpeta o nombre de archivo nombra otra plataforma (`prebuilds/win32-x64/`,
     `prebuilds/darwin-x64+arm64/`, `build/Release/oracledb-6.10.0-win32-x64.node`) no bloquea: el
     paquete elige en tiempo de ejecución el de su plataforma. oracledb trae los cinco en la misma
     carpeta, con la plataforma en el nombre.
   - Pero cada paquete con módulos nativos (la carpeta con `package.json` más cercana a cada
     `.node`) tiene que traer al menos un ELF: uno que solo trae binarios de otras plataformas no
     tiene nada que Linux pueda cargar.
   - El error nombra cada archivo y su formato (PE, Mach-O), sin suponer de dónde vino: puede
     estar versionado o venir del registro.
   - No se comprueba la arquitectura (x86-64 o arm64) ni la versión de la ABI. Un binario de otra
     plataforma en una ruta que la app carga igual en Linux (un PE dentro de `win32/` que se
     `require` sin mirar la plataforma) pasa el chequeo; lo atrapan el healthcheck y, en
     `-RollbackTo`, la vuelta automática.
5. **El plan dice desde qué commit y dónde se arma.** La fila `Origen` del plan y del resumen de
   `-Apply` muestra el commit y el lugar (WSL y su distribución, o el temporal de Linux), y los
   pasos listan los comandos y los chequeos. Si WSL no está disponible, o el equipo es macOS, el
   plan lo marca como bloqueante en vez de fallar. Si el proyecto tiene un `.npmrc` que no está
   versionado, el plan y el resumen avisan que el build no lo ve, y que esa configuración va en
   `~/.npmrc` del entorno de build (o en el `.npmrc` versionado, si no tiene secretos).
6. **Tres pasos separados, para pnpm.** El script tiene tres funciones: `prepare_tree` (desempaquetar
   el commit y comprobar el lockfile), `install_and_build` (npm) y `package_release` (chequeos y
   tarball). En PowerShell, `Invoke-NodeApiLinuxBuild` prepara el árbol y llama al script. El
   issue #191 cambia el paso de instalación y, si necesita la raíz del workspace, el de preparación,
   sin un segundo mecanismo.
7. **El major de Node del build tiene que ser el del servidor**, en los dos modos: build:false
   también corre `npm ci --omit=dev` en el entorno de build y compila ahí los módulos nativos.
   `-Plan` y el resumen de `-Apply` muestran una fila `Node` con las dos versiones. La del build se
   lee como la usa `Build-NodeApiPackage.sh` (el `node` del PATH, sin nvm). La del servidor se lee
   por ssh, para el usuario del despliegue, como la buscan `Install-NodeApi.sh` y
   `Manage-NodeProcess.sh` al arrancar la app: nvm si existe, luego el PATH; sin caer a
   `/usr/bin/node`. En `-Plan` viaja en el mismo sondeo del reporte; `-Apply` la vuelve a leer,
   porque el plan puede estar viejo.
   - Si los majors difieren, el plan lo marca como bloqueante y dice qué major instalar dónde, y
     `-Apply` se niega antes de confirmar, compilar o subir nada.
   - Si no se puede saber la versión del servidor, o no hay `node` en el build, también se bloquea:
     no se supone una versión.
   - `-Apply` le pasa el major del servidor al script, que lo compara con el `node` que va a correr
     `npm ci` (código 9). Así el chequeo es sobre el mismo binario que compila.
   - La única salida es explícita: `runtime.allowNodeMajorMismatch: true` en `publish.yaml`. El
     plan y el resumen lo muestran como aviso. Existe porque una app sin módulos nativos, o que
     solo usa addons N-API (estables entre majors), no gana nada con el bloqueo. Un valor que no
     sea un booleano de YAML falla. No cubre la versión desconocida.
   Lo comparan `New-NodeVersionProbeScript`, `ConvertFrom-NodeVersionOutput` y
   `Get-NodeApiNodeMajorCheck`.
8. **Después de arrancar, se mira con qué Node corre la app.** El sondeo del plan ve el node que
   usaría un arranque normal, pero pm2 puede arrancar la app con otro: `interpreter` en el
   ecosystem (modo fork), o el node del daemon de pm2 (modo cluster: los workers corren con él; y
   `pm2 startup` fija el node con que se instaló). El chequeo del plan queda como aviso temprano, y
   la comprobación de verdad es sobre los procesos vivos:
   - `Test-NodeProcessRelease.sh`, el sondeo de procesos de `-RollbackTo` (ADR 0027 §6), agrega a
     cada línea `PROC` la versión de Node del proceso: el binario de `/proc/<pid>/exe` (o el primer
     argumento de su línea de comando, si es una ruta) con `--version`.
   - El RELEASE de cada release registra `node_major=` (el major con que `npm ci` compiló), y
     `macss_release_details` lo expone, para que `-RollbackTo` compare contra el del destino.
   - `-Apply`, después del healthcheck y antes de declarar el éxito, corre ese sondeo y compara el
     Node de cada proceso con el major del build. De ese sondeo en el despliegue solo cuenta el
     Node: el resto sigue siendo la verificación del rollback (ADR 0027 §8). Un major distinto, o
     un Node que no se puede leer, falla el despliegue como un healthcheck que falla: el release
     queda activo y el error dice cómo volver (`-RollbackTo previous -Apply`). El despliegue no
     revierte solo, igual que con un healthcheck que falla.
   - En `-RollbackTo`, la misma comparación es parte de la verificación del destino: si falla, se
     vuelve sola al release de antes, como cualquier otra falla de la verificación. Un release
     anterior a este registro no tiene `node_major`: no se compara, y el texto lo dice.
   - `runtime.allowNodeMajorMismatch: true` lo convierte en un aviso, como en el plan.
   Lo comparan `ConvertFrom-NodeProcessProbe` y `Test-NodeProcessNodeMajor`.

## Consecuencias

- La carpeta del proyecto no cambia: `node_modules`, `dist` y lo generado quedan como estaban, y
  `npm run dev` sigue corriendo durante el despliegue.
- **Cambio de comportamiento:** con otro major de Node en WSL que en el servidor, `-Apply` se niega
  (antes desplegaba, y un addon que no fuera N-API fallaba al arrancar). También se niega si no
  puede leer la versión de Node del servidor. `-Apply` hace un ssh más antes del resumen.
- En Windows, build:true necesita `node` y `npm` dentro de WSL, y las herramientas de compilación
  si hay módulos nativos (`python3`, `make`, un compilador de C). Antes usaba el Node de Windows.
- **Cambio de comportamiento:** build:true sin repositorio git, o con cambios sin commitear sin
  `-AllowDirty`, ahora se niega. Antes desplegaba el árbol de trabajo.
- **Cambio de comportamiento:** `-Apply` falla después de arrancar si un proceso de la app corre con
  otro major de Node que el del build (por `interpreter` o por el daemon de pm2), o si no se puede
  leer con cuál corre. `-Apply` hace un ssh más después del healthcheck.
- El build ve solo lo versionado. Un `.npmrc` gitignoreado con un token, o un archivo generado que
  el build necesite, ya no están (el plan avisa del `.npmrc`); el `~/.npmrc` de WSL sí se aplica,
  no el del usuario de Windows. En un monorepo se archiva solo
  el subárbol del componente: un `tsconfig.json` que extiende un archivo de fuera falla, y es parte
  de lo que resuelve #191.
- Pruebas: `PublishNodeApiBuildTemp.Tests.ps1` (el commit y el árbol limpio, el plan, la carpeta
  intacta con un `.node` abierto, ELF, entrypoint; las que compilan se omiten sin WSL con node),
  `BuildNodeApiPackage.container.test.sh` (el script en un contenedor Linux) y
  `PublishNodeApiBuild.container.test.ps1` (una API TypeScript con un addon N-API compilado en WSL,
  desplegada en un contenedor con sshd y pm2, que responde desde el addon; con un nvm de prueba que
  da Node 20 en el servidor, el plan y `-Apply` bloquean antes de subir nada). El chequeo de Node:
  `PublishNodeApiNodeMajor.Tests.ps1` y, el de los procesos vivos, `NodeApiReleases.Tests.ps1` y
  `PublishNodeApiNodeRuntime.container.test.ps1` (un Node 20 en el servidor: con `interpreter` y
  con el daemon de pm2 en modo cluster, `-Apply` falla, `-RollbackTo previous` recupera, y
  `-RollbackTo` al release del `interpreter` vuelve solo; también cubre la estructura de oracledb
  y un `bash scripts/build.sh` en un repo con `core.autocrlf=true`).
