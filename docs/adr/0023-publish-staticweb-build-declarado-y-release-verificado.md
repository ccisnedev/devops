# ADR 0023: Publish-StaticWeb, build declarado en publish.yaml y release verificado por commit

**Estado:** Propuesto (2026-12-22)

**Relacionada con:** ADR 0002 (taxonomía Plan/Apply), ADR 0003 (identidad de release y árbol
limpio), ADR 0009 (paridad entre plan y apply), ADR 0010 (el destino sale del env file),
ADR 0012 (las deprecaciones fallan), ADR 0022 (el criterio del árbol sucio de Publish-DartApi),
issues #57 (nginx como código), #76 (verificar lo servido), #97 (versiones y vuelta atrás) y
#100 (nombre de despliegue propio).

## Contexto

`Publish-FlutterWeb` resuelve todo lo que necesita un sitio estático en un servidor con nginx:
releases en `/var/www/<name>/releases`, el symlink `current`, un site de nginx para un sitio
nuevo y la verificación final de lo que se sirve. Lo único propio de Flutter es la compilación
(`flutter build web`, los dart-defines) y que la versión sale de `pubspec.yaml`.

Otros sitios que se publican igual (un export estático de Next.js, Vite, Astro) no tenían
cmdlet. Al revisar `Publish-FlutterWeb` para generalizarlo aparecieron, además, cuatro límites:

1. **El release es solo la versión** (`v1.2.3`). Dos publicaciones de la misma versión con
   commits distintos escriben en el mismo directorio, y nada impide publicar cambios sin
   commitear. `Publish-NodeApi` y `Publish-DartApi` ya identifican cada release por versión y
   commit (ADR 0003, ADR 0022).
2. **El site de nginx siempre es de SPA** (`try_files $uri $uri/ /index.html`). Un export de
   Next.js genera un archivo por ruta (`/casos` → `casos.html`): con ese `try_files`, `/casos`
   muestra el inicio y lo inexistente nunca es 404.
3. **`current` se mueve con `ln -sfn`**, que borra y crea: entre los dos pasos no hay `current`.
4. **El zip de `Compress-Archive`** guarda rutas con `\`, y `unzip` avisa en cada despliegue.

## Decisión

### 1. Un cmdlet nuevo, `Publish-StaticWeb`, que ejecuta el build declarado

El módulo no aprende a compilar cada framework. `publish.yaml` declara el comando y la carpeta:

```yaml
name: panel            # opcional; por omisión, el name del paquete sin scope
port: 4100
build:
  command: npm run build
  output: out
routing: files         # spa (por omisión) | files
```

`name` y `version` salen de `package.json` o, si no hay, de `pubspec.yaml`. `name` se puede fijar
en `publish.yaml` porque el nombre de un paquete (`@org/web`) no siempre sirve como directorio y
nombre de site (issue #100). `build.output` debe estar dentro del proyecto y no ser la raíz,
porque el cmdlet la borra antes de compilar.

El comando corre en un `pwsh` hijo, en la carpeta del proyecto, con las variables del env file
elegido con `-EnvFile`, sin las `MACSS_*`. Muchos frameworks fijan la configuración al compilar
(`NEXT_PUBLIC_*`, `VITE_*`): la URL de la API de UAT y la de producción dan sitios distintos, y
deben salir del mismo archivo que elige el destino. El plan muestra solo los nombres de las
variables, porque se guarda en disco, y avisa de las que parecen secretos: si el build las
incrusta, quedan publicadas.

### 2. El release es `v{versión}+{commit}` y el árbol debe estar limpio

Mismo criterio que `Publish-DartApi`, ahora en un helper común (`Resolve-ReleaseIdentity`):
un árbol con cambios sin commitear hace fallar `-Apply`, salvo `-AllowDirty`, que marca el
release `-dirty`. `-Plan` lo muestra como aviso y no se niega (ADR 0009). Sin repositorio git,
el release es `v{versión}`.

### 3. El módulo escribe `macss-release.json` y la verificación exige el release completo

Antes de empaquetar, el cmdlet escribe en la salida del build:

```json
{"name":"panel","version":"1.2.3","release":"v1.2.3+abc1234"}
```

La verificación final (`Invoke-WebVerification`) lee ese archivo en el puerto de `publish.yaml`
y exige el release completo, no solo la versión: dos releases de la misma versión no se
distinguen de otro modo. `version.json` sigue siendo lo que lee `Publish-FlutterWeb`; el
archivo y la exigencia del release son parámetros opcionales con el comportamiento anterior por
omisión.

`Install-StaticWeb.sh` también rechaza un artefacto sin `index.html`, sin manifiesto o con el
manifiesto de otro release, antes de tocar nada.

### 4. Instalación verificada en un temporal y `current` atómico

El tar.gz se extrae en `releases/.staging-<pid>`, se verifica, se le dan permisos (directorios
755 y archivos 644) y recién entonces se renombra a `releases/<release>`. `current`
se cambia creando el enlace con otro nombre y renombrándolo encima (`mv -T`), que es un solo
`rename(2)`. Un `current` que es un directorio (un sitio publicado a mano) no se pisa: el script
se detiene antes de instalar.

Los releases anteriores se conservan. Limpiarlos (`keep`) y volver a uno (`-ShowReleases`,
`-RollbackTo`) es el flujo común de la issue #97, para todos los cmdlets.

### 5. El site de nginx sigue siendo de cada servidor; el modo de rutas solo aplica al crearlo

`Configure-NginxSite.sh` sigue creando el site solo si no existe (issue #57). Recibe un
`__ROUTING__` opcional:

| `routing` | `location /` | Para |
|---|---|---|
| `spa` (por omisión) | `try_files $uri $uri/ /index.html;` | Flutter Web, React, Vue |
| `files` | `try_files $uri $uri.html $uri/ =404;` y `error_page 404 /404.html;` | export de Next.js, Astro |

Sin el placeholder, el script se comporta como antes, que es como lo llama `Publish-FlutterWeb`.
Un site existente no se modifica: el plan comprueba que sirva desde `<webroot>/<name>/current`
y lo marca como bloqueante si no (el mismo sondeo de `Publish-FlutterWeb`). Cabeceras, TLS y
dominio quedan en el site del servidor.

### 6. tar.gz en lugar de zip

`tar` existe en Windows (bsdtar), Linux y macOS, guarda las rutas con `/` y el servidor lo abre
sin herramientas adicionales.

### 7. Publicar no usa sudo: la carpeta del sitio es del usuario de despliegue

`Publish-FlutterWeb` usa `sudo` en cada despliegue (`mkdir`, `chown www-data`, `ln`) porque
asume que todo bajo `/var/www` es de root. Eso obliga a dar al usuario de despliegue
`NOPASSWD: ALL`: quien tenga su llave SSH, incluido un runner de CI, es root del servidor.

Las tareas se separan en dos:

| Tarea | Cuándo | Quién |
|---|---|---|
| Crear `/var/www/<name>`, darla al usuario de despliegue, crear el site de nginx y recargar | Una vez por sitio | Un administrador, con su sudo |
| Escribir el release y mover `current` | En cada despliegue | El usuario de despliegue, sin sudo |

`Install-StaticWeb.sh` no usa sudo. Los archivos quedan del usuario de despliegue con 644/755:
nginx solo necesita leerlos, y que `www-data` sea dueño de lo que sirve le permitiría
modificarlo. El sondeo del plan comprueba quién despliega, si puede escribir en la carpeta y si
tiene sudo; una carpeta ajena o inexistente, o un site que hay que crear sin sudo, son
bloqueantes con el comando exacto de la preparación única. `Configure-NginxSite.sh` sigue
usando sudo, pero solo cuando el site no existe.

Llevar el mismo modelo a los demás cmdlets, y un `-Bootstrap` que ejecute la preparación única,
va en una issue aparte: cambia la propiedad de releases que ya existen.

## Consecuencias

- Un sitio estático de cualquier framework se publica con `-Init` / `-Plan` / `-Apply` /
  `-EnvFile`, como las APIs.
- `Publish-FlutterWeb` no cambia en esta versión. Pasar a ser un atajo de `Publish-StaticWeb`
  (con `flutter build web` como build preconfigurado y el release con commit) es un cambio
  incompatible para sus releases existentes y va aparte.
- Publicar no requiere sudo. Cada sitio nuevo requiere una preparación única por un
  administrador; el plan la detecta y da los comandos.
- La verificación mira el puerto de `publish.yaml`. Si el site existente escucha en otro puerto
  (un `:443` con dominio), el plan lo avisa y la verificación puede fallar aunque el release se
  haya instalado bien.

## Verificación

- `test/StaticWebHelpers.Tests.ps1`: configuración, variables del build, build, manifiesto,
  empaquetado, identidad del release y plan.
- `test/WebVerification.Tests.ps1`: exigencia del release completo y archivo configurable.
- `test/PublishStaticWeb.e2e.container.test.sh`: los scripts del servidor con nginx real
  (modos `files` y `spa`, dos releases de la misma versión, artefactos rechazados, `current`
  plano), instalando como un usuario sin sudo, con carpetas ajenas e inexistentes rechazadas, y
  el sondeo generado por el módulo.
- `test/PublishStaticWeb.container.test.ps1`: el cmdlet exportado, con `-Plan` y `-Apply`,
  contra un contenedor con sshd y nginx, desplegando como un usuario sin sudo: sin la
  preparación se detiene con los comandos; después publica.
- `test/PublishFlutterWeb.e2e.container.test.sh` sigue pasando sin cambios.
