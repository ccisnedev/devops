# ADR 0026: -ShowReleases y -RollbackTo, volver a un release que ya está en el servidor

**Estado:** Aceptado (2026-12-26)

**Relacionada con:** ADR 0002 (taxonomía Plan/Apply), ADR 0003 (identidad del release),
ADR 0009 (paridad entre plan y apply), ADR 0023 (Publish-StaticWeb), ADR 0027 (lo propio de
Publish-NodeApi), issue #97 (rollback como comando), issue #158 (releases `-dirty`).

## Contexto

Los cmdlets que despliegan en un servidor Linux dejan cada release completo en
`<app>/releases/<release>` y mueven el symlink `<app>/current`. Las versiones anteriores quedan
en el servidor, pero volver a una no es un comando: hay que entrar por ssh y reconstruir a mano
lo que el cmdlet sabe hacer (#97 documenta un caso real, con sus trampas).

Tampoco hay forma fiable de saber cuál era el release anterior. El orden alfabético no sirve, y
la fecha de la carpeta engaña: un redespliegue del mismo commit reescribe la carpeta.

Esta decisión define el flujo común a todos esos cmdlets y lo implementa primero en
`Publish-StaticWeb`, el caso sin proceso que reiniciar. `Publish-NodeApi` lo usa desde 10.6.0
(ADR 0027).

## Decisión

1. **Comandos.** En cada cmdlet de publicación:
   ```powershell
   <Cmdlet> -EnvFile .env.production -ShowReleases
   <Cmdlet> -EnvFile .env.production -RollbackTo previous -Plan
   <Cmdlet> -EnvFile .env.production -RollbackTo v1.2.3+abc1234 -Apply
   ```
   `-RollbackTo` sin `-Plan` ni `-Apply` solo muestra el plan: volver atrás nunca ocurre por
   omisión. `-ShowReleases` y `-RollbackTo` no compilan ni miran el árbol git.
2. **Historial en el servidor.** Cada cambio de `current` agrega una línea a
   `<app>/.macss/history`, separada por tabuladores: fecha UTC, acción (`deploy`, `rollback`,
   `revert`), release de origen (`-` si no había), release de destino y quién lo hizo. "Quién"
   es `usuario@equipo` de quien ejecuta el cmdlet: la cuenta del servidor es siempre la de
   despliegue y no lo dice. Si la línea no se puede escribir, el cambio queda hecho y se avisa.
3. **`previous`** es el release del que se salió en el último cambio, y solo si ese cambio es el
   que dejó `current` como está. Después de un rollback de A a B, `previous` es A: repetir
   `-RollbackTo previous` deshace el rollback. Los releases anteriores al historial no definen
   `previous`; no se deduce de fechas. Mientras no esté definido, hay que dar el nombre.
4. **`-ShowReleases`** solo lee. Muestra cada release con su fecha de despliegue (del
   historial; si no hay, la de la carpeta, marcada con `*`), su tamaño y si está completo; marca
   `current` y `previous` en la tabla y los nombra debajo; termina con los comandos de rollback
   con el mismo `-EnvFile`. Las fechas van en la hora local de quien lo ejecuta. Todo comando
   que el módulo sugiere (aquí, en el plan y en el mensaje final) escribe `-EnvFile` y
   `-RollbackTo` como argumentos válidos de PowerShell: entre comillas simples si tienen
   espacios o caracteres especiales, para que se puedan copiar y pegar.
5. **El destino.** Solo `previous` o el nombre exacto que da `-ShowReleases`: sin abreviaturas.
   El release activo como destino no hace nada y termina bien. Un destino `-dirty` se permite
   con una advertencia en el plan, hasta que se decida #158.
6. **`-Apply`.** Muestra el plan, se detiene ante un bloqueante (servidor que no responde,
   `current` que no es symlink, destino inexistente o incompleto, `previous` no definido) y pide
   confirmación (`-AutoApprove` la salta). En el servidor valida todo **antes** de mover
   `current`, bajo el bloqueo: que `current` siga siendo el que vio el plan, que el destino
   siga completo y, lo que el tipo de app exija del destino, que siga como lo vio el plan (en
   una API, el `PORT` con el que se va a verificar; ADR 0027 §4). Si algo no se cumple, no mueve
   `current` ni escribe el historial, y el error dice a qué apunta `current` según el servidor,
   no lo que vio el plan. Mueve `current` en un solo `rename(2)`, como el despliegue.
7. **Bloqueo.** El despliegue y el rollback toman `flock` sobre `<app>/.macss/lock` durante el
   cambio. Una segunda operación falla en el acto con un mensaje claro, sin esperar.
8. **Verificación y vuelta automática.** Después de mover `current`, se verifica lo mismo que
   en un despliegue. Si no verifica, `current` vuelve al release en que estaba (acción `revert`
   en el historial) y el comando falla diciéndolo. Si también falla la vuelta, el error dice en
   qué estado quedó y da los comandos manuales: el del symlink y, si la app tiene un proceso, el
   del reinicio. El estado es el que informa el servidor: toda salida con error del script que
   mueve `current` dice a qué apunta, que ya no es un symlink, que no existe o que no se pudo
   leer. Lo lee sin el bloqueo, así que lo dice también cuando otra operación lo tiene. Solo si
   el script no llegó a correr (ssh no conectó) el error dice dónde puede estar. Los comandos
   manuales se pegan tal cual en pwsh 7 y en Windows PowerShell 5.1: nunca llevan una comilla
   doble, porque 5.1 no la escapa al pasarle el argumento a `ssh.exe`. Un valor que la tiene va a
   bash como `$'...'` con `\x22`, así que la shell del usuario de despliegue tiene que ser bash.
9. **Lo propio de cada tipo de app** lo pone cada cmdlet: qué archivos hacen completo un
   release, qué hay que reiniciar y cómo se verifica.
   - `Publish-StaticWeb`: completo = `index.html` y `macss-release.json` que declara ese
     release; no hay nada que reiniciar; se verifica el `macss-release.json` que sirve nginx en
     el puerto de `publish.yaml`. Las pestañas abiertas siguen con la versión que cargaron hasta
     recargar, igual que después de un despliegue.
   - `Publish-NodeApi` (ADR 0027): completo = `RELEASE` que declara ese release y el
     entrypoint; el plan muestra las diferencias del `.env` (solo nombres de claves) y del
     puerto, y lo que no vuelve (base de datos, `shared/`, versión de Node); se reinicia por el
     mismo camino del despliegue y se verifica con el mismo healthcheck del despliegue (con
     `health.releaseField`, tiene que responder el release destino, y eso prueba que la
     respuesta la generó el código del destino) y con un sondeo de los procesos que detecta
     las fallas operativas comunes (ADR 0027 §6). Si no verifica, la vuelta también reinicia y
     verifica.
   - `Publish-DartApi`, en su propia PR, con el mismo esquema que Node.
10. **Una sola implementación.** El flujo de los puntos 4 a 8 es uno (`Invoke-ReleaseCommand`)
    y los scripts del servidor son genéricos (`List-Releases.sh`, `Switch-Release.sh`). Lo del
    punto 9 entra como un chequeo por tipo de app que se antepone al script
    (`ReleaseCheck-<tipo>.sh`) y como bloques que pasa cada cmdlet: filas extra del plan,
    verificación después del cambio y después de la vuelta, y el comando manual de reinicio.

## Consecuencias

- Volver atrás es un comando que no exige conocer el detalle del servidor, con plan previo,
  verificación y vuelta automática.
- Cada cambio de `current` queda registrado con quién lo hizo.
- Instalar o volver atrás necesita `flock` (util-linux) en el servidor. Desde 10.6.0 también
  `Publish-NodeApi` y `Publish-DartApi`, que comparten `Install-NodeApi.sh`.
- Los releases que ya existían antes de esta versión aparecen en `-ShowReleases` con la fecha
  de su carpeta y sin `previous` hasta el próximo despliegue o rollback.
- Fuera de esta decisión: la retención de releases (cuántos conservar, sin borrar nunca
  `current` ni `previous`) y el reemplazo sin hueco de un release que se vuelve a publicar
  sobre sí mismo.
