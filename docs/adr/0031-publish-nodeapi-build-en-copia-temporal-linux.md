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

Principio: el módulo comprueba lo que puede comprobar barato y directo, y falla con un error
claro. Que la app funcione, incluidos sus módulos nativos, lo comprueba su `/health`.

1. **build:true usa el mismo camino que build:false.** `Export-GitSubtreeTar` saca el subárbol del
   componente en HEAD con `git -c core.autocrlf=false -c core.eol=lf archive`: con
   `core.autocrlf=true`, el valor habitual en Windows, `git archive` entregaba CRLF y un
   `bash scripts/build.sh` fallaba en Linux. El `.gitattributes` del repositorio sigue mandando,
   como en todo `git archive`: un `eol=crlf` entrega CRLF, y lo marcado `export-ignore` no llega al
   build. `Build-NodeApiPackage.sh` lo desempaqueta en `mktemp -d`, en el sistema de archivos de
   Linux: en Windows, dentro de WSL (no en `/mnt/c`); en Linux, en el temporal del equipo. Si el
   temporal está en `/mnt/...`, falla. Con `MODE=build` corre ahí `npm ci --include=dev`,
   `npm run build` y `npm ci --omit=dev`, así que los módulos nativos se compilan para Linux. El
   paquete lleva la carpeta del entrypoint (`dist/main.js` → `dist/`), `node_modules` de
   producción, `package.json` y el ecosystem de pm2 si está versionado (`ecosystem.config.json`,
   `.cjs` o `.js`, los nombres que busca `Manage-NodeProcess.sh`); build:false lleva el árbol
   entero. La carpeta del proyecto solo se lee.
2. **WSL y no un contenedor de Docker.** Un contenedor permitiría fijar la versión de Node del
   build, pero agregaría Docker como requisito en el equipo y en los runners, y un segundo mecanismo
   al lado del de build:false. WSL ya es requisito de build:false en Windows, y en Linux no hace
   falta nada. macOS no sirve como entorno de build (`npm ci` compilaría para macOS): el plan lo
   muestra como bloqueante y `-Apply` se niega. El lugar del build lo resuelve un solo helper,
   `Get-NodeApiBuildEnvironment`.
3. **Árbol limpio en los dos modos, con el mismo `-AllowDirty`.** Con cambios sin commitear en el
   subárbol del componente, `-Apply` se niega, porque esos cambios no irían en el release.
   `-AllowDirty` despliega HEAD sin ellos y marca el release `-dirty`. Es lo que build:false ya
   hacía, aunque ADR 0003 §4 y el aviso decían que empaquetaba el árbol de trabajo: ahora el texto
   dice lo que pasa. Sin repositorio git, build:true también falla. Lo resuelve
   `Resolve-ReleaseIdentity -FromHead`; `-Plan` lo usa sin fallar (`-Lenient`) y muestra el
   problema como aviso o bloqueante.
4. **Antes de escribir el tarball solo se comprueba el entrypoint.** Los módulos nativos no se
   inspeccionan: `npm ci` los compila en Linux, así que de este build no sale un binario de
   Windows, y paquetes como oracledb traen a propósito binarios de otras plataformas y eligen el
   suyo al cargar. Un chequeo por formato daría falsos positivos o un aviso que siempre aparece.
   Si la app carga un binario equivocado, su `/health` falla.
5. **El plan dice desde qué commit y dónde se arma.** La fila `Origen` del plan y del resumen de
   `-Apply` muestra el commit y el lugar (WSL y su distribución, o el temporal de Linux), y los
   pasos listan los comandos. Si WSL no está disponible, o el equipo es macOS, el plan lo marca
   como bloqueante. Si el proyecto tiene un `.npmrc` que no está versionado, el plan y el resumen
   avisan que el build no lo ve, y que esa configuración va en `~/.npmrc` del entorno de build (o
   en el `.npmrc` versionado, si no tiene secretos).
6. **Tres pasos separados, para pnpm.** El script tiene tres funciones: `prepare_tree` (desempaquetar
   el commit y comprobar el lockfile), `install_and_build` (npm) y `package_release` (entrypoint y
   tarball). En PowerShell, `Invoke-NodeApiLinuxBuild` prepara el árbol y llama al script. El
   issue #191 cambia el paso de instalación y, si necesita la raíz del workspace, el de
   preparación, sin un segundo mecanismo.
7. **El major de Node del build tiene que ser el del servidor**, en los dos modos: build:false
   también compila los módulos nativos en el entorno de build. `-Plan` y el resumen de `-Apply`
   muestran una fila `Node` con las dos versiones. La del build es el `node` del PATH, como lo usa
   `Build-NodeApiPackage.sh`. La del servidor se lee por ssh, para el usuario del despliegue, como
   la buscan `Install-NodeApi.sh` y `Manage-NodeProcess.sh` al arrancar la app (nvm si existe,
   luego el PATH). Si los majors difieren, o no se puede leer alguno de los dos, el plan lo marca
   como bloqueante y dice qué instalar dónde, y `-Apply`, que vuelve a leerlas con la misma función
   (`Get-NodeApiNodeMajorCheck`), se niega antes de confirmar, compilar o subir nada. No hay
   opt-out: instalar el mismo major es la salida.

## Límites

- Solo se compara el node con que arrancaría la app. Si pm2 la arranca con otro (`interpreter` en
  el ecosystem, o el node del daemon en modo cluster), es un error de configuración que tiene que
  detectar el `/health` de la app; el módulo no inspecciona los procesos vivos.
- No se comprueba la arquitectura (x86-64 o arm64) de los módulos nativos ni que carguen.

## Consecuencias

- La carpeta del proyecto no cambia: `node_modules`, `dist` y lo generado quedan como estaban, y
  `npm run dev` sigue corriendo durante el despliegue.
- **Cambio de comportamiento:** con otro major de Node en WSL que en el servidor, o sin poder leer
  alguno de los dos, `-Apply` se niega (antes desplegaba, y un addon que no fuera N-API fallaba al
  arrancar). `-Apply` hace un ssh más antes del resumen.
- En Windows, build:true necesita `node` y `npm` dentro de WSL, y las herramientas de compilación
  si hay módulos nativos (`python3`, `make`, un compilador de C). Antes usaba el Node de Windows.
- **Cambio de comportamiento:** build:true sin repositorio git, o con cambios sin commitear sin
  `-AllowDirty`, ahora se niega. Antes desplegaba el árbol de trabajo.
- El build ve solo lo versionado. Un `.npmrc` gitignoreado con un token, o un archivo generado que
  el build necesite, ya no están (el plan avisa del `.npmrc`); el `~/.npmrc` de WSL sí se aplica,
  no el del usuario de Windows. En un monorepo se archiva solo el subárbol del componente: un
  `tsconfig.json` que extiende un archivo de fuera falla, y es parte de lo que resuelve #191.
- Pruebas: `PublishNodeApiBuildTemp.Tests.ps1` (el commit y el árbol limpio, el plan, la carpeta
  intacta con un `.node` abierto, entrypoint, CRLF, ecosystem; las que compilan se omiten sin WSL
  con node), `PublishNodeApiNodeMajor.Tests.ps1` (el chequeo de Node),
  `BuildNodeApiPackage.container.test.sh` (el script en un contenedor Linux) y
  `PublishNodeApiBuild.container.test.ps1` (una API TypeScript con un addon N-API compilado en WSL,
  desplegada en un contenedor con sshd y pm2, que responde desde el addon; con un nvm de prueba que
  da Node 20 en el servidor, o sin node, el plan y `-Apply` bloquean antes de subir nada).
