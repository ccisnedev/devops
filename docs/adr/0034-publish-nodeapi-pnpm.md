# ADR 0034: Publish-NodeApi despliega APIs manejadas con pnpm

**Estado:** Propuesto (2026-12-31)

**Relacionada con:** ADR 0031 (el artefacto se arma en una copia temporal del commit, en Linux; este
ADR cambia dos pasos de ese camino), ADR 0003, issue #191.

> **Nota (2026-12-31, issue #221).** Desde la enmienda de la ADR 0031, la copia temporal es un clon
> superficial de HEAD, con su `.git`, y lleva siempre el repositorio entero, con npm y con pnpm. Lo
> que aquí se dice de qué se archiva (§3) vale para qué cubre el guard de árbol limpio: con pnpm, el
> repositorio entero; con npm, el componente. Los comandos siguen corriendo en la carpeta del
> componente, ahora dentro del clon. El paquete de build:false sigue saliendo del mismo `git
> archive` de antes, según el gestor (con pnpm, el del repositorio entero; con npm, el del árbol del
> componente).

## Contexto

`Publish-NodeApi` solo conocía npm: `npm ci` para compilar y `npm ci --omit=dev` para el paquete.
Con una API manejada con pnpm eso falla, o peor, despliega sin avisar algo que no se probó:

- **`npm ci` no lee `pnpm-lock.yaml`.** Sin `package-lock.json` falla; con uno generado aparte
  instala versiones que nunca se probaron.
- **Los parches de `patchedDependencies` no se aplican.** npm instala la dependencia original sin
  decir nada: el despliegue termina bien y la app corre con otro comportamiento que el probado.
- **Los workspaces no funcionan.** La API vive en una subcarpeta, el lockfile y los parches en la
  raíz del workspace, y las dependencias internas usan `workspace:*`, que npm no resuelve. Además
  solo se archivaba el subárbol del componente, así que el build ni veía el lockfile.
- **`onlyBuiltDependencies`** decide qué dependencias pueden correr scripts de instalación. npm no
  lo lee.

## Decisión

El gestor de paquetes se declara una vez, donde el ecosistema ya lo declara: el campo
`packageManager`. pnpm hace lo que solo pnpm sabe (encontrar su workspace, comparar el lockfile con
la configuración, aplicar parches, correr los scripts de build permitidos y armar un
`node_modules` autocontenido). El módulo elige los comandos, los corre en la copia temporal de
Linux de ADR 0031 y empaqueta el resultado. **No hay claves nuevas en `publish.yaml`.**

1. **Qué gestor.** El campo `packageManager` del `package.json` más cercano que lo tenga, desde la
   carpeta del componente hacia arriba hasta la raíz del repositorio (la búsqueda de Corepack). Lo
   resuelve `Resolve-NodeApiPackageManager`; las carpetas que mira salen del prefijo que da git, así
   que nunca sale del repositorio.

   | Campo | Resultado |
   |---|---|
   | ausente, o `npm@…` | npm, igual que antes |
   | `pnpm@X.Y.Z`, X ≥ 10 | el camino de pnpm, con exactamente esa versión |
   | cualquier otro: `yarn@…`, `bun@…`, `pnpm@9.…`, un rango, un tag, un sufijo `+sha…` | bloqueante en `-Plan`, y `-Apply` se niega antes de compilar, conectarse o subir nada; el mensaje nombra el archivo, el campo, el valor y un ejemplo (`"packageManager": "pnpm@10.34.10"`) |

   **Por qué pnpm ≥ 10:** en pnpm 9, `pnpm deploy` vuelve a resolver las dependencias de producción
   en lugar de instalar el lockfile (sigue a la configuración cuando el lockfile no coincide), y
   deja dentro de `node_modules` un symlink de vuelta al workspace de origen. Desde pnpm 10,
   `pnpm deploy` arma un lockfile propio a partir del compartido. pnpm 9 no tiene releases desde
   marzo de 2025.

   Sin el campo, o con `npm@…`, el build usa el npm del entorno de build, como antes: la versión
   de npm declarada no se instala.

2. **Qué binario de pnpm.** Esa versión exacta, instalada con npm en el temporal del build
   (`npm install --prefix <tmp>/pm pnpm@X.Y.Z`) y borrada con él. npm ya es requisito del entorno
   de build. No Corepack: Node 25 y posteriores no lo traen, y `corepack enable` necesita escribir
   en la carpeta `bin` de node, que una instalación en `/usr/local` no le da a un usuario normal.
   Nada se instala global.

3. **Qué se archiva.**
   - **pnpm:** `git archive` del repositorio entero en HEAD, porque la raíz del workspace
     (lockfile, `pnpm-workspace.yaml`, parches, paquetes hermanos) puede estar arriba del
     componente. Los comandos corren en la carpeta del componente dentro de esa copia, y pnpm
     encuentra su workspace. El módulo no necesita saber dónde está la raíz del workspace.
   - **npm:** igual que antes, el subárbol del componente.
   - El guard de árbol limpio (`-AllowDirty`) cubre lo que se archiva: con pnpm, el repositorio
     entero. Si no, un cambio sin commitear en el lockfile o en un parche no iría en el release, y
     ningún aviso lo diría. El aviso del plan dice "el repositorio tiene cambios sin commitear".

4. **Un camino, dos pasos que dependen del gestor.** `Build-NodeApiPackage.sh` conserva sus tres
   etapas. Recibe el gestor (`npm` o `pnpm@X.Y.Z`) y la carpeta del componente dentro del archivo
   como argumentos obligatorios, igual que el modo: no supone ninguno.

   | Etapa | npm | pnpm |
   |---|---|---|
   | instalar | `npm ci --include=dev` (solo build:true) | `pnpm install --frozen-lockfile` (los dos modos) |
   | compilar (build:true) | `npm run build` | `pnpm run build` |
   | dependencias de producción | `npm ci --omit=dev`, en el lugar | `pnpm --filter . deploy --prod --config.force-legacy-deploy=false <tmp>/prod` |
   | empaquetar | la salida del build (la carpeta del entrypoint), `package.json` y el ecosystem de pm2 desde la carpeta del componente; `node_modules` desde la carpeta de producción (la misma, con npm) | igual |

   - **Por qué el install congelado corre en los dos modos:** `pnpm deploy` no compara
     `patchedDependencies` con el lockfile. Un parche declarado en la configuración y ausente del
     lockfile se despliega sin aplicar, con código de salida 0. El install congelado falla en eso,
     en un parche editado después de escribir el lockfile, en un parche que ya no aplica y en un
     parche que no coincide con ningún paquete.
   - **Por qué `--filter .`:** elige el paquete de la carpeta actual, así que no hacen falta ni su
     nombre ni la raíz del workspace.
   - **Por qué `--config.force-legacy-deploy=false`:** mantiene el deploy sobre el lockfile
     compartido aunque el repositorio configure `forceLegacyDeploy`. El módulo pasa el valor y no
     lee la configuración del repositorio.
   - **Por qué la salida del build sale de la carpeta del componente y no de la de deploy:**
     `pnpm deploy` copia lo que incluiría `pnpm pack`. Un `.gitignore` del paquete que liste `dist`,
     o un campo `files` sin él, dejaría la salida del build fuera de la carpeta de deploy.
   - El build corre el script `build` del paquete, como con npm. Si hay paquetes internos que
     compilar antes, lo hace ese script.
   - El chequeo de major de Node de ADR 0031 §7 sigue igual: pnpm también compila los módulos
     nativos en el entorno de build.

5. **Chequeos.** No hay chequeos nuevos del artefacto. Sigue el del entrypoint de ADR 0031.
   Parches, coherencia del lockfile y scripts de build permitidos los prueba el install congelado
   de pnpm, y su mensaje se muestra tal cual, sin traducir. Los módulos nativos los prueba el
   `/health` de la app. Que ningún symlink salga del paquete es una aserción de las pruebas, no un
   chequeo en cada despliegue. Cada fallo de pnpm tiene su código de salida en el script (13
   instalar pnpm, 14 install congelado, 15 deploy), y el error de `-Apply` repite la línea `ERROR:`
   del script; el mensaje de pnpm queda arriba, en la salida del build.

6. **Plan.** La fila `Origen` dice qué commit, qué árbol (con pnpm, el repositorio entero en HEAD y
   la ruta del componente), el gestor, su versión y el archivo que lo declara. Los pasos listan los
   comandos exactos. El log del build muestra `pnpm -v`.

## Límites

- **El `node_modules` del release es una instalación de producción nueva.** Lo que un build
  escriba dentro de `node_modules` no viaja; por ejemplo, un cliente de base de datos generado en
  su lugar por defecto. Hay que generarlo en la salida del build. Si la app no arranca sin él, su
  `/health` falla y el despliegue se revierte.
- `pnpm deploy` solo funciona dentro de un workspace. Un proyecto pnpm de un solo paquete agrega un
  `pnpm-workspace.yaml` (solo con ajustes). Lo dice el error de pnpm.
- pnpm 10.0 a 12.1 necesita `injectWorkspacePackages: true` para el deploy. Lo dice el error de
  pnpm.
- Las dependencias internas del workspace viajan como las publicaría `pnpm pack` (`files`,
  `.npmignore`).
- `pnpm deploy` no corre los scripts de instalación de un paquete del workspace ni de una
  dependencia `file:` a un tarball (pnpm 10.34). Un addon nativo tiene que venir de un registro
  (con `onlyBuiltDependencies`) para compilarse en el deploy.
- El store de pnpm vive en el home del entorno de build, como la caché de npm.
- Las dependencias cuyo script de instalación descarga algo (un binario de un host externo)
  necesitan ese host desde el entorno de build.
- Si el componente declara un `packageManager` y la raíz del workspace otro, el módulo usa el del
  componente (el más cercano), y pnpm lee lo suyo de su workspace. No se comparan.

## Consecuencias

- Con `packageManager` ausente o `npm@…`, el tarball tiene la misma lista de archivos que antes:
  lo fija una prueba.
- **Cambio de comportamiento:** un `packageManager` que no sea npm ni pnpm ≥ 10 exacto
  (`yarn@…`, `pnpm@9…`, un rango) ahora bloquea. Antes se desplegaba con npm, que ignoraba el
  lockfile y los parches de ese gestor.
- Con pnpm, el árbol limpio se exige en todo el repositorio, no solo en el componente.
- `Build-NodeApiPackage.sh` exige sus seis argumentos; el modo ya no tiene valor por defecto.
- Pruebas: `PublishNodeApiPackageManager.Tests.ps1` (la elección del gestor, el plan, el bloqueo y
  el guard del repositorio entero), `BuildNodeApiPackage.container.test.sh` (la lista de archivos
  de npm de antes; un workspace pnpm en los dos modos, con `dist` aunque el `.gitignore` del
  paquete lo liste, sin devDependencies ni symlinks que salgan del paquete; el lockfile
  desactualizado y cuatro fallos de parches, cada uno en los dos modos, con el mensaje de pnpm y
  sin tarball) y `PublishNodeApiBuild.container.test.ps1` (un workspace con un addon N-API de un
  registro local, desplegado en el contenedor con sshd y pm2: responde con el paquete interno, el
  código parcheado y el addon; la carpeta del repositorio queda intacta con un `.node` abierto; el
  lockfile desactualizado falla sin subir nada; un cambio sin commitear fuera del componente se
  niega sin conectarse; yarn bloquea en el plan y en `-Apply`). Esa prueba ahora usa un
  `known_hosts` propio en lugar del `~/.ssh/known_hosts` del usuario.
