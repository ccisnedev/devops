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
   componente en HEAD, y `Build-NodeApiPackage.sh` lo desempaqueta en `mktemp -d`, en el sistema de
   archivos de Linux: en Windows, dentro de WSL (no en `/mnt/c`); en Linux, en el temporal del
   equipo. Si el temporal resulta estar en `/mnt/...`, el script falla. Con `MODE=build` corre ahí
   `npm ci --include=dev`, `npm run build`, comprueba el entrypoint y corre `npm ci --omit=dev`, así
   que los módulos nativos se compilan para Linux. El paquete lleva la carpeta del entrypoint
   (`dist/main.js` → `dist/`), `node_modules` de producción, `package.json` y
   `ecosystem.config.js` si está versionado, igual que antes. La carpeta del proyecto solo se lee.
2. **WSL y no un contenedor de Docker.** Un contenedor permitiría fijar la versión de Node del
   build, pero agregaría Docker como requisito en el equipo y en los runners, y un segundo mecanismo
   al lado del de build:false. WSL ya es requisito de build:false en Windows, y en Linux no hace
   falta nada. El costo: la versión de Node de WSL puede no ser la del servidor, y un módulo nativo
   que no usa N-API queda atado al ABI del major con que se compiló. Eso ya pasaba con build:false.
   Lo cubre la decisión 7. Si hace falta fijar la versión del build, se puede agregar un contenedor
   como otra estrategia de `Get-ProdModulesPlan`.
3. **Árbol limpio en los dos modos, con el mismo `-AllowDirty`.** Con cambios sin commitear en el
   subárbol del componente, `-Apply` se niega, porque esos cambios no irían en el release.
   `-AllowDirty` despliega HEAD sin ellos y marca el release `-dirty`. Es lo que la implementación
   de build:false ya hacía, aunque ADR 0003 §4 y el aviso decían que empaquetaba el árbol de
   trabajo: ahora el texto dice lo que pasa. Sin repositorio git, build:true también falla. Lo
   resuelve `Resolve-NodeApiSourceCommit`. `-Plan` lo usa sin fallar (`-Lenient`): con el árbol
   sucio marca el release `-dirty` y lo avisa, y sin repositorio git muestra un bloqueante.
4. **Chequeos antes de escribir el tarball**, en los dos modos: el entrypoint tiene que estar en el
   paquete, y cada `*.node` tiene que ser ELF. Un binario dentro de una carpeta con el nombre de
   otra plataforma (`prebuilds/win32-x64`, `prebuilds/darwin-x64+arm64`) no bloquea: el paquete
   elige en tiempo de ejecución el de su plataforma. El error nombra cada archivo y su formato (PE,
   Mach-O). No se comprueba la arquitectura (x86-64 o arm64) ni la versión de la ABI.
5. **El plan dice desde qué commit y dónde se arma.** La fila `Origen` del plan y del resumen de
   `-Apply` muestra el commit y el lugar (WSL y su distribución, o el temporal de Linux), y los
   pasos listan los comandos y los chequeos. Si WSL no está disponible, el plan lo marca como
   bloqueante en vez de fallar.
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
- El build ve solo lo versionado. Un `.npmrc` gitignoreado con un token, o un archivo generado que
  el build necesite, ya no están; el `~/.npmrc` de WSL sí se aplica. En un monorepo se archiva solo
  el subárbol del componente: un `tsconfig.json` que extiende un archivo de fuera falla, y es parte
  de lo que resuelve #191.
- Pruebas: `PublishNodeApiBuildTemp.Tests.ps1` (el commit y el árbol limpio, el plan, la carpeta
  intacta con un `.node` abierto, ELF, entrypoint; las que compilan se omiten sin WSL con node),
  `BuildNodeApiPackage.container.test.sh` (el script en un contenedor Linux) y
  `PublishNodeApiBuild.container.test.ps1` (una API TypeScript con un addon N-API compilado en WSL,
  desplegada en un contenedor con sshd y pm2, que responde desde el addon; con un nvm de prueba que
  da Node 20 en el servidor, el plan y `-Apply` bloquean antes de subir nada). El chequeo de Node:
  `PublishNodeApiNodeMajor.Tests.ps1`.
