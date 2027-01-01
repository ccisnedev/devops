# ADR 0031: Publish-NodeApi arma el artefacto de build:true en una copia temporal del commit, en Linux

**Estado:** Propuesto (2026-12-29) · **Enmendada** (2026-12-31, issue #221: la copia temporal es un
clon superficial de HEAD, con su `.git`)

> **Enmienda — la copia temporal es un clon de git, no solo los archivos del commit.**
> Lo que sigue en pie: se arma desde HEAD, en un directorio temporal del sistema de archivos de
> Linux, y la carpeta del proyecto solo se lee. Lo que cambia es cómo se llena ese directorio: ya
> no con `git archive` del subárbol del componente (§1), que no traía `.git` y hacía fallar todo
> `npm run build` que llamara a git, sino con un clon superficial del commit HEAD, y el build corre
> en la carpeta del componente dentro del clon. El detalle, al final: [Enmienda: el build corre en
> un clon superficial de HEAD](#enmienda-el-build-corre-en-un-clon-superficial-de-head-issue-221).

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

## Enmienda: el build corre en un clon superficial de HEAD (issue #221)

### Contexto

Con §1, el directorio temporal tenía los archivos del commit pero no `.git`. Hasta 10.x el build
corría en la carpeta del proyecto, que es un árbol de trabajo de git, y desde 11.0.0 fallaba todo
`npm run build` que usara git: un script de empaquetado para una API sin compilación que exige el
árbol limpio (`git status --porcelain`), copia lo commiteado con `git archive HEAD -- .` a `dist/`
y registra `git rev-parse --short HEAD`; o un build que estampa la versión con `git describe`.

### Decisión

1. **El directorio temporal es un clon superficial del commit HEAD**, con su `.git`: `git status
   --porcelain` está vacío, `git archive HEAD` funciona y `git rev-parse HEAD` da el sha real del
   commit, no uno sintético. En un monorepo el build corre en la carpeta del componente dentro del
   clon (`code/api`), así que un pathspec relativo (`git archive HEAD -- .`) se comporta como en la
   carpeta del proyecto. El clon lleva todo el repositorio en ese commit, no solo el componente: un
   build que lee un archivo de fuera del componente (un `tsconfig` base) ahora lo encuentra.
2. **El repositorio del proyecto solo se lee, con el git del equipo.** `Export-GitHeadPack` corre
   `rev-parse`, `symbolic-ref`, `for-each-ref`, `rev-list --objects --no-walk` y `pack-objects
   --stdout`, que no escriben objetos, refs, config ni el índice; con `--stdout`, `pack-objects`
   tampoco deja temporales en `objects/pack` (así funciona aunque esa carpeta sea de solo lectura
   o el temporal esté en otro sistema de archivos), y el pack se copia byte a byte desde la salida
   estándar, sin pasar por texto. Escribe en el temporal del equipo dos archivos, que se borran al
   terminar:
   un pack con el commit HEAD, su árbol entero y los tags anotados que apuntan a HEAD (sin la
   historia), y la lista de refs (HEAD, su rama o nada con HEAD separado, y esos tags).
   `Build-NodeApiPackage.sh` arma el clon con el git de Linux: `git init`, `git index-pack`, las
   refs, `.git/shallow` (los padres del commit quedan cortados, como en `git clone --depth 1`),
   `core.autocrlf=false`, `core.eol=lf` y un `reset --hard`. El clon no tiene remoto: no puede
   leer ni escribir el repositorio del proyecto. Antes, el script descarta las variables de git
   heredadas (`GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, las de `git rev-parse
   --local-env-vars` y la config de `git -c`): si Publish-NodeApi corre desde un hook, el git del
   build no actúa sobre otro repositorio. Si un paso del clon falla, el script sale con el código
   17 y una línea `ERROR:` que dice cuál (por ejemplo, un repositorio sha256 con un git anterior a
   2.29 en WSL). En Windows, el script corre con `wsl.exe -e bash`, que pasa las rutas tal cual:
   con `wsl.exe -- bash`, el shell de Linux expandía un `$` y se rompía con una comilla. Funciona igual desde un worktree (`.git` es un archivo) y con HEAD
   separado. Las pruebas comparan, antes y después del build, la huella de todos los archivos de
   la carpeta, `.git` incluido, `git count-objects -v`, `git for-each-ref`, `git status
   --porcelain` y el `config`.
3. **El sha corto es el del release.** Con pocos objetos git abrevia a menos caracteres: el clon
   toma como `core.abbrev` el largo de `git rev-parse --short HEAD` en el proyecto, y un build que
   registra el sha corto da el mismo que `v{version}+{sha}`.
4. **build:false empaqueta lo que daba `git archive`.** El fuente sale del mismo `git archive`
   que antes, corrido en la raíz del clon: con npm, el árbol del componente (`git archive
   HEAD:code/api`: aplican sus `.gitattributes`, no los de más arriba, y `export-subst` no se
   expande); con pnpm, el repositorio entero y de él la carpeta del componente (aplican todos los
   `.gitattributes`). Un `eol=crlf` da CRLF, y el `.git` del clon no viaja. Se le suma lo que la
   instalación dejó sin versionar en la carpeta del componente (`node_modules`, archivos
   generados), como antes. Un archivo versionado que un script de instalación modifique viaja como
   está en HEAD. build:true sigue empaquetando la carpeta del entrypoint,
   `node_modules`, `package.json` y el ecosystem.
5. **git es requisito del entorno de build** (en Windows, dentro de WSL; Ubuntu lo trae). Sin git,
   el script falla antes de `npm ci` con un mensaje que dice qué instalar (código 16).

**Por qué no otras formas de clonar.** `git clone --depth 1` de una ruta local ignora `--depth`
(hace falta `file://` o `--no-local`). Con `git clone --no-local --depth 1 file://...` desde WSL, el
git de Linux leería el repositorio por `/mnt/c`, y el `.git` de un worktree apunta a una ruta de
Windows (`gitdir: C:/...`) que no resuelve; hacer ese clon con el git de Windows y pasarlo a WSL
deja en el clon la config de Windows (`core.filemode=false`, `core.symlinks=false`,
`core.ignorecase=true`). `git bundle create` de HEAD lleva toda la historia; uno hecho desde un clon superficial pide ese
clon intermedio en el equipo, y el repositorio que sale de él no queda marcado como superficial
(`git log` falla por el padre que falta). El pack de un solo commit evita todo eso: el git de Windows solo lee, y el
repositorio del clon lo crea el git de Linux.

### Límites

- **Sin historia.** El clon tiene un solo commit: `git log` muestra ese, y `git describe`
  encuentra solo los tags que apuntan a HEAD (sin ellos falla, salvo con `--always`, que da el
  sha). `git rev-list --count HEAD` da 1. No hay remoto ni otras ramas.
- **Con npm, el build ve el repositorio entero.** Antes veía solo el subárbol del componente;
  ahora una configuración que se busca hacia arriba desde la carpeta del componente (un
  `.npmrc`, un `tsconfig`, un `.babelrc` o un `package.json` de la raíz) aplica, y un
  `workspaces` en el `package.json` de la raíz puede cambiar lo que hace `npm ci`.
- **Un clon parcial o un checkout disperso del componente no se usan.** Sin un remoto del que
  pedir los objetos que falten, un clon parcial falla en cuanto git necesita uno (un `git archive
  HEAD` del repositorio entero); se transfiere el árbol entero del commit, sin la historia. El
  checkout disperso ahorraría disco, pero dejaría fuera los archivos de otros componentes que un
  build puede leer. En un monorepo grande eso es más que el subárbol que copiaba §1.
- **Submódulos:** quedan como carpetas vacías, como con `git archive`.
- **Git LFS:** los archivos quedan como punteros (`GIT_LFS_SKIP_SMUDGE=1`): los objetos de LFS no
  están en el pack. Con `git archive`, en un equipo con git-lfs y los objetos descargados, llegaba
  el contenido. Un build que necesite esos archivos tiene que bajarlos él.
- `export-ignore` y `export-subst` ya no se aplican al directorio del build (es un checkout, como
  la carpeta del proyecto); siguen aplicando al paquete de build:false (punto 4).

### Pruebas

`PublishNodeApiBuildTemp.Tests.ps1` (`Export-GitHeadPack`: el commit, las refs, lo que no está
commiteado no viaja, el repositorio y un worktree con HEAD separado quedan idénticos, también con
`objects/pack` de solo lectura y con la salida en otro sistema de archivos; y, con WSL o Linux, un
build en `code/api` que corre `git status --porcelain`, `git archive HEAD -- .`, `git rev-parse` y
`git describe`, sin dejar nada en el temporal del equipo, y build:false en un componente con
espacios, una comilla y un `$` en la ruta y un archivo `eol=crlf`),
`BuildNodeApiPackage.container.test.sh` (el script en un contenedor Linux: el mismo build,
build:false en el componente con los finales de línea byte a byte, un worktree, el directorio
temporal borrado también cuando el build falla, sin git, un `GIT_DIR` heredado y un paso del clon
que falla) y `PublishNodeApiBuild.container.test.ps1` (el
build de la API TypeScript también escribe `git rev-parse --short HEAD`, y el release lo lleva).
