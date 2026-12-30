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
   - `current` y `previous` (el de `macss_history_previous`: el destino de `-RollbackTo previous`);
   - el release recién desplegado (un redespliegue del mismo nombre);
   - un release que usa algo que corre o puede volver a arrancar: un proceso con su directorio de
     trabajo, su ejecutable, un archivo abierto o mapeado (un log, una base local, un módulo
     nativo) o una ruta absoluta de su línea de comando dentro del release; un proceso de pm2
     registrado desde ahí aunque esté detenido (`pm_cwd`, `pm_exec_path`) o guardado en el dump
     de `pm2 resurrect`; el `WorkingDirectory` o `ExecStart` de la unidad de systemd de la app;
   - un nombre que el módulo no escribe (`^[A-Za-z0-9][A-Za-z0-9._+-]*$`), un release que es un
     symlink, o una carpeta que no resuelve a `<app>/releases/<release>`;
   - `shared/`, `.macss/` y las carpetas ocultas (`.staging-*`): no son releases.

   Los protegidos cuentan dentro de `keep`. Si ya son más que `keep`, se borra todo lo no
   protegido y el plan lo dice.

   Si no se puede saber qué está en uso (hay procesos de pm2 registrados y no hay `node` para
   leer su lista, o el sondeo no terminó), no se borra nada. Para pm2 solo se consulta un daemon
   que ya corre (no se arranca uno para mirar); la lista que devuelve trae el entorno de cada
   proceso, así que se lee con `node` y solo salen el nombre y las dos rutas. De los procesos
   solo se muestra el pid y su nombre, nunca la línea de comando ni el entorno.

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

6. **Cómo se borra.** Cada release se renombra primero a `releases/.prune-<release>-<pid>` (un
   solo `rename`: ningún listado ni rollback lo ve a medias) y después se borra con
   `rm -rf --one-file-system`, con sudo si la app usa `runtime.useSudo`. Un symlink dentro del
   release (el `.env` que apunta a `shared/`) se borra como enlace; lo que apunta queda. Cada
   borrado agrega al historial una línea `prune <release> -`; `macss_history_previous` las salta,
   porque no mueven `current`.

7. **Comando propio.** `<Cmdlet> -PruneReleases` muestra el plan (qué se borra, cuánto se libera,
   qué se conserva y por qué) y guarda el reporte; `-PruneReleases -Apply` lo confirma y borra.
   Mismas reglas y mismo bloqueo; no compila, no sube nada, no mira el árbol git ni reinicia.
   `-Keep <n>` reemplaza a `releases.keep` para esa ejecución. Aquí un problema sí es un error:
   borrar es lo único que hace el comando.

8. **Alcance.** `Publish-NodeApi`, `Publish-DartApi` y `Publish-StaticWeb`. `Publish-FlutterWeb`
   queda fuera: su instalación no usa el bloqueo ni el historial de ADR 0026, así que no hay
   `previous` confiable ni forma de excluir un despliegue en curso.

## Consecuencias

- Lo que la app escribe dentro de su carpeta de release (subidas, logs, una base local) se borra
  con el release. Eso tiene que vivir en `shared/` (ADR 0014); el template de publish.yaml lo
  advierte. Un archivo abierto por un proceso protege su release, pero un archivo que nadie tiene
  abierto no.
- El sondeo corre como el usuario de despliegue: los procesos de otros usuarios no se ven en
  `/proc`. Lo que declaran pm2 (del usuario de despliegue) y la unidad de systemd sí cuenta.
- Una versión anterior del módulo que lea un historial con líneas `prune` no encuentra
  `previous` (su cálculo las toma como el último cambio). El error es seguro: pide el nombre del
  release en lugar de adivinar.
- `List-Releases.sh` agrega una séptima columna a `REL:` (la última vez que fue `current`); el
  módulo sigue leyendo la salida de seis columnas.
- Sin `releases.keep` no cambia nada: ni el despliegue ni `-Plan` sondean el uso.
