# ADR 0027: -ShowReleases y -RollbackTo en Publish-NodeApi

**Estado:** Propuesto (2026-12-24)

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
   - de dónde sale la configuración: el `.env` propio de cada release, o `shared/.env` (y entonces
     no cambia ni se comparan claves);
   - las claves del `.env` que solo tiene el release activo y las que solo tiene el destino,
     **por nombre**. Ningún valor sale del servidor: el sondeo solo lee nombres y `PORT`;
   - `PORT` del activo y del destino. Un cambio es un aviso: nginx sigue apuntando al puerto
     actual.
4. **Bloqueantes propios:** el destino no tiene `RELEASE` o no lo declara, le falta el
   entrypoint, o no declara `PORT` en su `.env` (o en `shared/.env`). No se supone 8080: el
   despliegue tampoco lo supone (#83), y verificar un puerto adivinado daría un falso verde o un
   falso rojo.
5. **Reinicio.** Por el mismo camino que el despliegue: `Manage-NodeProcess.sh` con los mismos
   valores, armado por la misma función (`New-NodeProcessScript`). Con pm2, `delete` + `start`
   desde `current` + `save` (con el ecosystem, si el release lo trae); con systemd, `restart` de
   la unidad. Así no aparece la trampa de #110.
6. **Verificación**, las dos cosas:
   - el healthcheck en el `PORT` del destino, con `health.retries`, `health.interval` y el
     `basePath`, el mismo script y los mismos valores que el despliegue (`New-NodeHealthcheck`);
   - que cada proceso de la app corre desde `releases/<destino>`: el `realpath` de
     `/proc/<pid>/cwd` de los procesos de pm2 cuyo `cwd` o script está bajo `/opt/app/<name>`, o el
     `MainPID` de la unidad de systemd. Un proceso que corre desde otro release, que está
     detenido, que corre desde fuera de `releases/` o que no se puede leer es un fallo, aunque el
     healthcheck esté en verde.
7. **Si no verifica**, `current` vuelve al release en que estaba (acción `revert`), se reinicia
   por el mismo camino y se verifica de nuevo. El error dice por qué falló el destino y si el
   release de origen quedó corriendo y verificado. Si la vuelta tampoco verifica, o no se pudo
   mover `current`, el error dice en qué estado quedó y da los comandos manuales (el symlink y el
   reinicio).
8. **El despliegue también.** `Publish-NodeApi -Apply` toma el mismo `flock`, mueve `current` en
   un solo `rename(2)` (antes era `ln -sfn` directo), se niega si `current` existe y no es un
   symlink, y agrega la línea `deploy` al historial. Con `useSudo: true`, `.macss` se crea con
   sudo y queda del usuario de despliegue, para que el historial y el bloqueo no necesiten sudo.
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
- `Test-NodeProcessRelease.sh` informa desde qué release corre cada proceso de la app.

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
