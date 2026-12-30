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
   falta nada. El costo: la versión de Node de WSL puede no ser la del servidor; un módulo nativo
   que no usa N-API depende de esa versión. Eso ya pasaba con build:false. Si hace falta fijar la
   versión, se puede agregar un contenedor como otra estrategia de `Get-ProdModulesPlan`.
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

## Consecuencias

- La carpeta del proyecto no cambia: `node_modules`, `dist` y lo generado quedan como estaban, y
  `npm run dev` sigue corriendo durante el despliegue.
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
  desplegada en un contenedor con sshd y pm2, que responde desde el addon).
