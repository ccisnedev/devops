# Migración a macss-devops 11.0.0

La 11.0.0 es una release de ruptura (ADR 0030 §6). Esta guía dice, por cambio, qué deja de
funcionar, cómo saber si le afecta y qué hacer. Cada PR de la serie agrega su sección.

## pm2: cada app del ecosystem tiene que declarar su `cwd` en `current` (#148)

**Qué cambia.** Con `processManager: pm2`, `Publish-NodeApi` y `Publish-DartApi` ya no despliegan
si una app del ecosystem no resuelve su `cwd` a `current` (o a una carpeta dentro de `current`),
o si su `script` resuelve a una ruta dentro de `releases/`.
Hasta la 10.x esto era un AVISO que salía después de arrancar, con el proceso ya anclado al
release físico: un `pm2 restart`, un `pm2 resurrect` o un `-RollbackTo` posterior seguían
corriendo el código de ese release (#110). Ahora es un error, antes de cambiar nada (ADR 0005 §4).

**A quién afecta.** A los proyectos pm2 que versionan un `ecosystem.config.json`,
`ecosystem.config.cjs` o `ecosystem.config.js` escrito a mano sin `cwd`, con un `cwd` relativo,
con `cwd: __dirname` o con un `cwd` fuera de `current`, y a los que calculan un `script` absoluto
desde la carpeta del release (`script: path.join(__dirname, 'dist/main.js')`): pm2 guarda esa
ruta física y la sigue corriendo aunque el `cwd` sea `current`. Los proyectos que declaran `runtime.env`
o `runtime.processes` en `publish.yaml` ya usan el ecosystem que genera el módulo, que declara
`cwd` por `current`, y no cambian; salvo que un proceso declare un `cwd` absoluto fuera de
`current`, que ahora también se rechaza. Los proyectos systemd no cambian.

**Cómo saberlo.** `Publish-NodeApi -Plan` muestra una fila `Ecosystem:`:

- con el ecosystem generado o un `.json` a mano, `BLOQUEANTE` y las apps que fallan;
- con un `.js` o `.cjs` (o un `.json` que es una expresión JavaScript), que el servidor lo evalúa
  en `-Apply` (es código: no se ejecuta en la máquina del operador). Revise a mano que cada app
  declare el `cwd` y que su `script` sea relativo o esté dentro de `current`.

`Publish-DartApi -Plan` no tiene esa fila: revise el ecosystem del repositorio a mano; el
servidor aplica la misma revisión en `-Apply`, antes de mover `current`.

En un servidor, `pm2 jlist` dice cómo quedó registrada cada app hoy: si `pm_cwd` o
`pm_exec_path` empiezan con `/opt/app/<app>/releases/`, el ecosystem de ese proyecto no pasa.

**Qué hacer.** Una de dos:

1. Declarar el `cwd` absoluto por `current` en cada app del ecosystem:

   ```js
   // ecosystem.config.cjs
   module.exports = {
     apps: [
       { name: 'api',    script: 'server.js', cwd: '/opt/app/api/current' },
       { name: 'worker', script: 'worker.js', cwd: '/opt/app/api/current' },
     ],
   };
   ```

2. O declarar los procesos en `publish.yaml` y quitar el ecosystem del repositorio: el módulo
   genera `ecosystem.config.json` con el `cwd` correcto, y ese archivo gana sobre un `.js` o `.cjs`.

   ```yaml
   runtime:
     processManager: pm2
     entrypoint: server.js
     processes:
       - name: api
         script: server.js
       - name: worker
         script: worker.js
   ```

**Qué pasa si no se corrige.**

- Con un `.json` (o un ecosystem generado con un `cwd` fuera de `current`): `-Plan` lo marca
  BLOQUEANTE y `-Apply` se niega antes de confirmar; no se sube nada.
- Con un `.js` o `.cjs`: `-Apply` sube el release y `Install-NodeApi.sh` se niega antes de mover
  `current` (sale con 7; con 8 si el ecosystem no se pudo evaluar: lanza un error, no termina en
  30 s, es un módulo ESM o una app no declara `script`). `current`, el historial y el proceso que
  corre quedan como estaban. La carpeta del release subido queda en `releases/` sin activar,
  como tras cualquier despliegue fallido; bórrela a mano si no la va a usar.
- En cada arranque desde un ecosystem, `Manage-NodeProcess.sh` repite la revisión antes de
  `pm2 delete` (7 u 8: pm2 no se tocó).
- `-RollbackTo` a un release desplegado con la 10.x cuyo ecosystem no pasa: `-Plan` lo marca
  BLOQUEANTE en la fila `Ecosystem` y `-Apply` se niega antes de mover `current`. Para volver a
  ese código, corrija el ecosystem y despliegue de nuevo, o corrija el archivo dentro del release
  en el servidor.
- Si un rollback no verifica y vuelve al release de origen, esa vuelta no se niega aunque el
  ecosystem del origen no pase (ya corría así): arranca igual y avisa con `AVISO:`. Corríjalo en
  el próximo despliegue.

**Otros detalles.**

- Un `ecosystem.config.json` se evalúa como lo hace pm2: se aceptan un BOM, comentarios y comas
  finales; no puede usar `require` (pm2 tampoco lo deja), y un comentario `//` en la última línea
  necesita un salto de línea después.
- Un `ecosystem.config.js` con `export default` (un proyecto con `"type": "module"`) no lo carga
  pm2 con `require`: el despliegue sale con 8 y lo dice. Use `ecosystem.config.cjs` con
  `module.exports`, o `runtime.processes`.
- Un `script` absoluto fuera de la carpeta de la app (por ejemplo, un binario del sistema) se
  acepta.
- No hay opción para saltar la revisión.
