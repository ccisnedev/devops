# ADR 0033: Retención de releases con releases.keep

**Estado:** Aceptado (2026-12-30)

**Relacionada con:** ADR 0002 (taxonomía Plan/Apply), ADR 0009 (paridad entre plan y apply),
ADR 0014 (sharedPaths), ADR 0026 (releases, `current`, historial y bloqueo), ADR 0027 (lo propio
de Publish-NodeApi), issue #110 (pm2 guarda la ruta resuelta de un release), issue #193.

## Contexto

Los cmdlets que despliegan como `<app>/releases/<release>` + `<app>/current` (ADR 0026) dejan
cada release en el servidor y ninguno los borra. En un servidor que se despliega a menudo se
juntan decenas de releases y decenas de GB, hasta que el disco se llena y el despliegue
siguiente falla. Borrarlos a mano es justo lo que el módulo tiene que evitar: no se sabe a
simple vista cuál es `previous`, si un proceso de pm2 sigue apuntando a un release viejo (#110)
ni si la app escribe algo dentro de su carpeta.

## Decisión

1. **Política por app, opt-in.** `publish.yaml` declara cuántos releases conservar:
   ```yaml
   releases:
     keep: 5
   ```
   `keep` cuenta `current`. Tiene que ser un entero de YAML >= 2 (`current` y el anterior, para
   que siempre quede a qué volver); un valor menor, un texto (`'5'`), un booleano o un decimal
   fallan en `-Plan` y en `-Apply` antes de tocar el servidor. Sin la clave no se borra nada,
   como antes. `-Init` escribe `keep: 5`.

2. **Cuándo.** Después de un despliegue que verificó (healthcheck de las APIs, verificación del
   release servido de un sitio), como un paso aparte: su propio ssh y el mismo bloqueo de la app
   (`macss_lock`). Un despliegue que falla no borra nada. Un problema de la retención (el
   bloqueo tomado, permisos, ssh, `current` que ya no es el release desplegado) es un aviso con
   el comando para repetirla, nunca un despliegue fallido: el código nuevo ya está corriendo y
   verificado.

3. **Qué no se borra nunca.**
   - `current` y `previous` (el de `macss_history_previous`: el destino de `-RollbackTo previous`).
     Si el historial no define `previous` (no hay historial, alguien movió `current` a mano, no se
     pudo escribir), se protege el release más reciente después de `current` como *previous
     probable*, sin que dependa de que sobre un lugar de `keep`;
   - el release recién desplegado (un redespliegue del mismo nombre);
   - un release que usa algo que corre o puede volver a arrancar: un proceso con su directorio de
     trabajo, su ejecutable, un archivo abierto o mapeado (un log, una base local, un módulo
     nativo) o una ruta absoluta de su línea de comando dentro del release; un proceso de pm2
     registrado desde ahí aunque esté detenido (`pm_cwd`, `pm_exec_path`) o guardado en el dump
     de `pm2 resurrect`; el `WorkingDirectory` o `ExecStart` de la unidad de systemd de la app;
   - un proceso que arrancó por `<app>/current/...` con el directorio de trabajo fuera del
     release (`cd / && node <app>/current/dist/main.js`) sigue leyendo del release que era
     `current` cuando arrancó, aunque después `current` se haya movido: el kernel no deja rastro
     de ese release. Se calcula con el historial (punto 9): el release es el `hacia` del último
     cambio anterior al arranque del proceso, con un margen de 2 s que protege los dos lados de un
     cambio. Si no se puede ubicar el arranque entre dos cambios (no hay historial, `current` se
     movió a mano después del último cambio registrado, o la hora del servidor saltó y el
     historial no tiene con qué compararla), no se sabe qué está en uso y no se borra nada: el
     plan nombra el pid, para reiniciarlo;
   - lo que no es un release del módulo: un nombre con otra forma que la que escribe el módulo
     (`^v[0-9][A-Za-z0-9.+-]*$`, como `v1.2.3+abc1234`; una carpeta `backup_2024` que alguien
     dejó ahí no se toca), un release que es un symlink, o una carpeta que no resuelve a
     `<app>/releases/<release>`;
   - `shared/`, `.macss/` y las carpetas ocultas (`.staging-*`): no son releases.

   Los protegidos cuentan dentro de `keep`, salvo lo que no es un release del módulo, que se
   conserva sin ocupar un lugar. Si ya son más que `keep`, se borra todo lo no protegido y el plan
   lo dice.

   Si `current` no apunta exactamente a `releases/<release>` (una cadena de symlinks como
   `current -> live -> releases/X`, o una subcarpeta como `current -> releases/X/dist`), el
   nombre que lee el módulo no es el de un release y `previous` no se puede calcular: no se borra
   nada, en el plan ni en el servidor (código 4), y el release al que llega `current` queda
   protegido igual. El plan de un despliegue no se bloquea por eso: el despliegue vuelve a
   apuntar `current` a `releases/<release nuevo>`.

   Si no se puede saber qué está en uso (hay procesos de pm2 registrados y no hay `node` para
   leer su lista, pm2, `node` o `systemctl show` no contestan en `MACSS_PM2_TIMEOUT` segundos
   (30), o el sondeo no terminó), no se borra nada. Un daemon de pm2 colgado no deja la app
   bloqueada: el sondeo se rinde y suelta el bloqueo. Cada llamada corre con `timeout -k 5`, así
   que un proceso que ignora SIGTERM muere con SIGKILL 5 s después; son tres llamadas como mucho,
   y el sondeo tiene el bloqueo como mucho unos 105 s (3 × 35) más lo que tarde en recorrer
   `/proc`. Para pm2 solo se consulta un daemon que ya corre: `pm2.pid` tiene
   que ser un proceso vivo que se llame PM2 (un pid viejo puede ser ahora otro proceso, y
   `pm2 jlist` sin daemon arrancaría uno, que heredaría el bloqueo). La lista que devuelve trae
   el entorno de cada proceso, así que se lee con `node` y solo salen el nombre y las dos rutas.
   De los procesos solo se muestra el pid y su nombre, nunca la línea de comando ni el entorno.

4. **Orden.** Se conservan los usados más recientemente: la última vez que el release fue
   `current` según el historial (`deploy`, `rollback` o `revert`); si el historial no lo tiene,
   la fecha de despliegue (la del historial, la del propio release o la de la carpeta, como en
   `-ShowReleases`). Un release al que se volvió con `-RollbackTo` es reciente aunque se haya
   desplegado hace meses.

5. **Una sola selección (ADR 0009).** Qué se borra lo decide una función pura
   (`Select-ReleasesToPrune`) con el sondeo de `List-Releases.sh` (que con `__USAGE__=1` también
   dice qué releases están en uso). La usan `-Plan` (simulando el estado después del despliegue),
   `-ShowReleases` (marca lo que sobra), `-PruneReleases` y la retención después de `-Apply`. El
   servidor no elige: `Prune-Releases.sh` recibe la lista y, bajo el bloqueo, vuelve a comprobar
   todo (que `current` sea el que vio el sondeo, `previous`, el uso, el nombre y la ruta), porque
   entre el sondeo y el borrado pudo pasar algo. Lo que dejó de poder borrarse queda (`KEPT`).

6. **Cómo se borra.** En dos fases, para que el bloqueo dure lo que dura un `rename` y no lo que
   dura borrar gigas: la primera limpieza de una app con decenas de releases puede tardar
   minutos, justo cuando un `-RollbackTo previous` puede hacer falta.
   - Bajo el bloqueo, cada release se renombra a `releases/.prune-<release>-<pid>-<arranque>`
     (`<arranque>`: el campo 22 de `/proc/<pid>/stat`; un pid se reutiliza, el par no). Ese
     `rename` es el punto sin vuelta atrás: ningún listado ni rollback lo ve después (los nombres
     que empiezan con `.` no se listan), y el borrado queda registrado en ese momento, con el
     nombre de la carpeta apartada.
   - Después se suelta el bloqueo y se borra lo apartado con `rm -rf --one-file-system`, con sudo
     si la app usa `runtime.useSudo`. Un despliegue o un rollback pueden correr mientras tanto.
   - El tamaño liberado es el que midió el sondeo: el servidor no vuelve a medir con `du`.
   - Un symlink dentro del release (el `.env` que apunta a `shared/`) se borra como enlace; lo que
     apunta queda.
   - Una carpeta que quedó (un `rm` que falló, un ssh que se cortó, un Ctrl-C entre las dos
     fases) aparece en `-ShowReleases` y en el plan como *a medio borrar*. La siguiente retención
     la adopta bajo el bloqueo y la borra, solo si el proceso que la dejó ya no existe (otro
     proceso con el mismo pid y otro arranque no cuenta como vivo): la de un borrado que sigue
     corriendo no se toca. La adopta como `.prune-<release>-s<pid viejo>-<pid>-<arranque>`, que
     no choca con el release del mismo nombre si se borra en la misma corrida. Si el proceso que
     la dejó murió y su `rm` quedó huérfano y corriendo, dos `rm -rf` sobre el mismo árbol solo
     borran, y `-f` ignora lo que el otro ya borró.
   - Solo se lista o se barre una carpeta `.prune-*` con esa forma, un nombre de release del
     módulo y una línea en `prune.log` que la nombra. Una carpeta `.prune-algo` que alguien hizo
     a mano en `releases/` no se toca.

   Los borrados no van al historial. El historial sigue siendo una línea por cada cambio de
   `current`, porque un módulo anterior toma su última línea como el último cambio: una línea
   `prune` ahí le haría perder `previous` justo después de un despliegue. Van a
   `<app>/.macss/prune.log`, con cinco campos: `<fecha> prune <release> <carpeta apartada>
   <quién>`, y `<fecha> sweep <carpeta> <carpeta adoptada> <quién>` por cada carpeta a medio
   borrar que se barre.

7. **Comando propio.** `<Cmdlet> -PruneReleases` muestra el plan (qué se borra, cuánto se libera,
   qué se conserva y por qué) y guarda el reporte; `-PruneReleases -Apply` lo confirma y borra.
   Mismas reglas y mismo bloqueo; no compila, no sube nada, no mira el árbol git ni reinicia.
   `-Keep <n>` reemplaza a `releases.keep` para esa ejecución. Aquí un problema sí es un error:
   borrar es lo único que hace el comando.

8. **Alcance.** `Publish-NodeApi`, `Publish-DartApi` y `Publish-StaticWeb`. `Publish-FlutterWeb`
   queda fuera: su instalación no usa el bloqueo ni el historial de ADR 0026, así que no hay
   `previous` confiable ni forma de excluir un despliegue en curso.

9. **La hora del servidor.** Para saber qué release era `current` cuando arrancó un proceso no
   alcanza con fechas. La fecha del symlink no sirve sola: `cp -a`, `rsync -a`, `tar` o un
   `touch -h` la dejan más vieja que el cambio real. Y las fechas del historial y la de arranque
   de un proceso (`btime` + ticks) no se pueden comparar si la hora saltó entre las dos: una VM
   que vuelve de un estado guardado salta hacia adelante, y eso mueve `btime` y con él el
   arranque calculado de todos los procesos, pero no las fechas ya escritas.

   Por eso cada cambio de `current` agrega al historial un sexto campo, `<boot_id>:<ticks>`: en
   qué arranque del sistema se hizo y en qué tick de ese arranque, tomado del campo 22 de
   `/proc/self/stat` de un proceso que arranca en ese momento, el mismo reloj en que el kernel
   da el arranque de cualquier proceso, que no salta cuando se corrige la hora. Los lectores
   anteriores solo leen los campos 1 a 4 (`macss_history_previous`, `List-Releases.sh`), así que
   el historial sigue siendo compatible.

   Con eso, cada cambio queda antes, después o cerca del arranque de un proceso:
   - por los ticks, si el cambio es de este arranque del sistema;
   - siempre antes, si es de otro arranque (todo proceso vivo arrancó en este), o si está antes,
     en el archivo, de un cambio de otro arranque: el orden del archivo es el orden real;
   - si no tiene ticks (lo escribió un módulo anterior) y no hay un cambio de otro arranque
     después de él, no se sabe. Su fecha no sirve: un salto de hora hacia adelante después de
     escribirlo mueve `btime`, y con él el arranque calculado del proceso, pero no esa fecha, y
     nada en el historial lo delata. Tampoco sirve compararla con `btime` para decidir que es de
     un arranque anterior: el mismo salto (una VM guardada durante días) la deja antes de
     `btime` aunque sea de este arranque.

   El proceso arrancó entre el último cambio que quedó antes y el primero que quedó después.
   Lo que no se pudo ubicar entre los dos se protege entero (sus dos lados). Si el orden no
   cierra o no hay un cambio antes del arranque, no se sabe. La fecha del symlink solo se usa
   para notar que `current` se movió a mano después del último cambio registrado (el symlink es
   más nuevo que ese cambio); entonces solo se sabe si el proceso arrancó después del symlink, y
   solo si la hora es confiable y hay cambios de este arranque que lo confirman.

## Consecuencias

- Lo que la app escribe dentro de su carpeta de release (subidas, logs, una base local) se borra
  con el release. Eso tiene que vivir en `shared/` (ADR 0014); el template de publish.yaml lo
  advierte. Un archivo abierto por un proceso protege su release, pero un archivo que nadie tiene
  abierto no.
- El sondeo corre como el usuario de despliegue: los procesos de otros usuarios no se ven en
  `/proc`. Lo que declaran pm2 (del usuario de despliegue) y la unidad de systemd sí cuenta.
- Tampoco se ve lo que todavía no corre: una tarea de cron (o un timer de otro usuario) que
  arranca desde una ruta de un release viejo falla después de que se borre. Tiene que usar
  `<app>/current/...`.
- Un cambio a menos de 2 s del arranque de un proceso protege los dos releases.
- Un proceso que arrancó por `current/` antes del primer cambio de `current` hecho con este
  módulo (con un historial sin ticks en este arranque del sistema) da *no se sabe*: la retención
  no borra nada hasta que se reinicie ese proceso, o hasta que el sistema se reinicie después de
  un cambio con ticks. Es el costo de no adivinar con fechas que pueden haber saltado.
- La hora (que un cambio de este arranque tenga una fecha que coincide con `btime` + sus ticks,
  y que las fechas no retrocedan) solo se usa para decidir si un proceso arrancó después de un
  movimiento a mano de `current`, y solo si es confiable. Si un kernel anterior a 5.5 cuenta el arranque
  de los procesos sin el tiempo suspendido, la fecha de un cambio no coincide con `btime` + sus
  ticks y la hora se toma como no confiable: se protege más o no se borra, nunca de más.
- Un módulo anterior que conviva durante la transición sigue leyendo el mismo historial: los
  borrados no lo cambian, así que `previous` y `-ShowReleases` le siguen funcionando.
- `List-Releases.sh` agrega una séptima columna a `REL:` (la última vez que fue `current`); el
  módulo sigue leyendo la salida de seis columnas.
- Sin `releases.keep` no cambia nada: ni el despliegue ni `-Plan` sondean el uso.
