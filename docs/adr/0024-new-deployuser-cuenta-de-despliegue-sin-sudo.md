# ADR 0024: New-DeployUser, la cuenta de despliegue de un servidor sin sudo

**Estado:** Propuesto (2026-12-22)

**Relacionada con:** ADR 0002 (taxonomía Plan/Apply), ADR 0009 (paridad entre plan y apply),
ADR 0023 §7 (publicar sin sudo), issue #149 (todos los cmdlets sin sudo y `-Bootstrap`).

## Contexto

`Publish-StaticWeb` publica sin sudo (ADR 0023 §7): la carpeta de la app tiene que ser del
usuario que despliega. Falta la pieza anterior, la cuenta misma. Sin una convención, cada
servidor termina con una solución distinta: desplegar con la cuenta personal de un
administrador, darle `NOPASSWD: ALL` a una cuenta de servicio, o una cuenta creada a mano con
derechos de más (por ejemplo en el grupo `docker`, que equivale a root).

`New-SshAccess` ya genera una llave, la instala en `authorized_keys` (con sudo si la cuenta es
otra) y agrega el alias, pero exige que la cuenta exista y no comprueba sus derechos.

## Decisión

1. **Convención de nombres.** El alias SSH es `<vm>-<usuario>`. La cuenta de despliegue se
   llama `deploy`; `-User` admite otro nombre cuando `deploy` está ocupado o una política lo
   exige. La llave es una por servidor, en `~/.ssh/<vm>-<usuario>`, para poder revocar un
   servidor sin tocar los demás. El administrador conserva su alias de siempre.
2. **La cuenta.** `useradd --create-home --shell /bin/bash --user-group`, sin clave (`*`): solo
   entra con su llave y nunca podría responder a sudo. Se usa `*` y no `!` porque, con
   `UsePAM no`, sshd trata `!` como cuenta bloqueada y rechaza también la llave.
3. **Sin derechos de administración.** La cuenta no puede estar en `sudo`, `wheel`, `admin` ni
   `docker`, ni tener reglas de sudoers. Si una cuenta existente los tiene, es un bloqueante
   con el comando para quitarlos; el cmdlet nunca cambia por su cuenta los derechos de una
   cuenta existente.
4. **Plan/Apply.** `-Plan` solo lee: en el servidor usa `sudo -n`, que nunca pide clave; si el
   sudo del administrador pide clave, las reglas de sudoers y la llave autorizada quedan como
   "no verificable" y las comprueba `-Apply`. `-Apply` muestra el mismo plan, se detiene ante
   un bloqueante y pide confirmación.
5. **Una sola conexión con sudo.** La creación de la cuenta y la instalación de la llave
   (`Install-AuthorizedKey.sh`, el mismo script de `New-SshAccess`) van en un único script por
   el alias del administrador, con tty solo cuando sudo pide clave: una sola vez la clave.
6. **Verificación como la cuenta nueva.** Al final entra con el alias nuevo, en modo batch, y
   exige que `id -un` sea la cuenta y que `sudo -n true` falle.
7. **Alcance.** Solo la cuenta, por servidor. Las carpetas de cada app y los sites de nginx son
   por app: los indica el `-Plan` de cada `Publish-*` y los hará su `-Bootstrap` (#149). Pasar
   pm2 a la cuenta de despliegue también queda en #149.

## Consecuencias

- Crear la cuenta de despliegue es un comando con plan, idempotente y verificado, igual en
  cualquier servidor.
- Los despliegues dejan de necesitar sudo: quien tenga la llave de `deploy` solo puede escribir
  lo que es de `deploy`.
- Un servidor puede tener varias cuentas de despliegue (`-User`) sin romper la convención del
  alias.
- El sudo con clave del administrador se pide de forma interactiva: `-Apply` en ese caso no es
  desatendido (sí lo es con `-AutoApprove` cuando el sudo del administrador no pide clave).

## Verificación

- `test/DeployUserHelpers.Tests.ps1`: destino derivado del alias, estado local de la llave y
  del alias, lectura del sondeo y bloqueantes del plan.
- `test/NewDeployUser.container.test.ps1`, contra sshd real: `-Plan` no cambia nada; `-Apply`
  crea la cuenta sin clave ni sudo, la llave y el alias, y verifica; un segundo `-Apply` no
  duplica nada; una cuenta en `docker` bloquea sin cambios; el sudo con clave es un aviso;
  `-User` sigue la convención del alias.
- No cubierto por pruebas automáticas: `-Apply` con un sudo que pide clave (interactivo).
