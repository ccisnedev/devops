# ADR 0022: Publish-DartApi, binario nativo compilado en local y proceso sin intérprete

**Estado:** Propuesto (2026-12-21)

**Relacionada con:** ADR 0002 (taxonomía Plan/Apply), ADR 0003 (identidad de release y árbol
limpio), ADR 0004 y ADR 0010 (el destino sale del env file), ADR 0005 (ecosistema pm2 como
datos), ADR 0009 (paridad entre plan y apply), ADR 0012 (las deprecaciones fallan), ADR 0014
(la configuración de runtime vive en el servidor), ADR 0015 (el env file llega a CI como secreto).

## Contexto

Las APIs Dart (shelf) se desplegaban a mano. `Publish-NodeApi` ya resuelve todo lo que no es
específico del lenguaje: releases versionados con symlink `current`, `.env` por entorno, pm2 o
systemd, guarda del puerto, healthcheck, `-Plan` / `-Apply` con confirmación. Lo único propio de
Dart es el artefacto: no hay `node_modules` ni fuentes que interpretar, hay un ejecutable.

Dos opciones que se evaluaron para el servidor y se descartaron:

- **Un contenedor por API.** Añade un runtime de contenedores, un registro de imágenes y otro
  modelo de despliegue (ADR 0006) a una flota que ya se opera con `/opt/app/<name>` y pm2. Para
  un solo binario estático no aporta aislamiento que se necesite.
- **Instalar el SDK de Dart en el servidor y compilar allí.** Obliga a mantener el SDK en cada
  servidor, y a que el servidor tenga acceso a pub.dev y a las dependencias por ruta del
  repositorio. Es lo contrario de la decisión de Node (ADR 0003): el servidor no compila.

## Decisión

### 1. Se compila en local un binario nativo y se despliega como un release más

`Publish-DartApi` ejecuta, desde la raíz del proyecto:

```
dart pub get
dart compile exe <runtime.entrypoint> -o <tmp>/bin/server --target-os=linux --target-arch=x64 -DAPP_VERSION=<versión>
```

El entrypoint por omisión es `bin/server.dart`. `APP_VERSION` queda compilada en el binario como
constante de entorno. La compilación es **en el sitio**, no en una copia del proyecto: las
dependencias por ruta (`path: ../shared_pkg`) se resuelven relativas al `pubspec.yaml`, y copiar
el proyecto las rompe. El binario se escribe fuera del árbol, en un temporal, para no ensuciarlo.

Después se verifica que el archivo exista y que sea un ELF (sus cuatro primeros bytes son
`7F 45 4C 46`): si el SDK ignora `--target-os`, el ejecutable sería de Windows y fallaría en el
servidor sin explicación.

### 2. La compilación cruzada exige Dart 3.8 o superior, y se comprueba

`--target-os` en `dart compile exe` existe desde Dart 3.8. Antes, el binario sale para el
sistema del equipo que compila. El cmdlet ejecuta `dart --version`, interpreta
`Dart SDK version: x.y.z` y falla antes de pedir confirmación si la versión es menor o no se
puede leer: sin versión no hay garantía. `-Plan` no cambia nada y no se niega (ADR 0009):
muestra el resultado de la compuerta del SDK como bloqueante, y un árbol sucio como dato, y
sigue con el resto del reporte.

La compilación cruzada permite desplegar desde Windows y macOS sin WSL ni contenedor de
compilación. Los scripts anteriores `Build-DartBinary.sh` (copiaba el proyecto a un temporal de
WSL) e `Install-RemoteBinary.sh` (instalaba con `sudo` y escribía un respaldo con una variable
sin expandir) no los usaba nadie y contradecían este diseño; se eliminan.

### 3. Identidad y release

`name` y `version` salen de `pubspec.yaml`. `publish.yaml` admite un `name:` opcional que lo
sobrescribe: el nombre de un paquete puede llevar mayúsculas y el proceso de pm2, la unidad de
systemd y el directorio remoto conviene que estén en minúsculas. Sin override, un nombre con
mayúsculas se usa tal cual y el cmdlet avisa. El nombre acaba en rutas remotas y en un unit
file, así que solo admite letras, dígitos, `_`, `.` y `-`.

El release es `v{version}+{sha}` con el mismo helper que Node (`Get-ReleaseId`). Como el binario
se compila de lo que hay en disco, se aplica la regla de procedencia que ADR 0003 fijó para
`build:false`: un árbol con cambios sin commitear **falla**, y `-AllowDirty` lo permite marcando
la release `-dirty`. Fuera de un repositorio git el release es `v{version}`.

### 4. Paquete, destino y configuración

El tar.gz lleva `bin/server` y el env file elegido con `-EnvFile` como `.env`, sin las claves
`MACSS_DEPLOY_*` (ADR 0004). Si `.env` está en `runtime.sharedPaths` (ADR 0014), no viaja: vive en
`shared/` y el release lo enlaza, y `-Apply` comprueba antes de desplegar las claves de
`.env.example` y toma `PORT` del servidor, igual que Node. `-PushShared` sube el contenido de
`shared/` y su salida nombra a `Publish-DartApi`.

El destino sale de `MACSS_DEPLOY_SSH_ALIAS` en el env file o del entorno del proceso (ADR 0004,
ADR 0010), y el env file llega a CI como secreto (ADR 0015, el workflow escribe `.env.ci` y llama
con `-EnvFile .env.ci`).

El `basePath` del health no puede venir de un `package.json`: se declara en `api.basePath` de
`publish.yaml`. El healthcheck es `http://127.0.0.1:<PORT><basePath>/health` y usa
`health.retries` y `health.interval` de `publish.yaml`.

### 5. El proceso se arranca sin intérprete, con el directorio de trabajo en `current`

- **pm2** (por omisión): `pm2 start <current>/bin/server --interpreter none --cwd <current>`, o
  `"interpreter": "none"` en el ecosystem generado cuando se declara `runtime.env` o
  `runtime.processes` (ADR 0005). Sin esa opción pm2 elige un intérprete por la extensión del
  archivo y ejecutaría el binario con `node`.
- **systemd**: `ExecStart=<current>/bin/server` y `WorkingDirectory=<current>`.
- El `cwd` es el symlink `current`, no el directorio físico del release: la app Dart lee su
  `.env` del directorio de trabajo, y un `pm2 restart` tras cambiar `current` (rollback) tiene
  que tomar el release nuevo (issue #110).
- Se mantiene la guarda de puerto (`wait_port_free`): el despliegue falla limpio si un proceso
  ajeno retiene `PORT`.

### 6. Se generalizan los scripts remotos de Node, no se duplican

`Manage-NodeProcess.sh`, `Install-NodeApi.sh` y `Healthcheck.sh` ganan placeholders
**opcionales** (`__INTERPRETER__`, `__NODE_VERSION__=none`, `__EXECUTABLE__`, `__ENV_IN_TARBALL__`,
`__CMDLET__`, `__RETRIES__`, `__INTERVAL__`). Sin ellos el script es el de Node: las pruebas de
contenedor existentes siguen sin cambios. El shell del instalador y el de la guarda de puerto son
los mismos que ya se prueban para Node, y un segundo script habría que mantenerlo alineado a
mano. El coste es el prefijo `Node` en el nombre de dos archivos que ya no son solo de Node.

Si el healthcheck falla, el cmdlet falla con la ruta de los logs y **no revierte** el symlink,
exactamente como `Publish-NodeApi`: la release nueva queda activa y el rollback es cambiar
`current` y reiniciar el proceso.

## Alternativas descartadas

- **Contenedor por API:** ver Contexto.
- **Compilar en WSL o en el servidor:** WSL ata el cmdlet a Windows y a una distro; el servidor
  pasaría a necesitar el SDK y la red. La compilación cruzada nativa lo hace innecesario.
- **Copiar el proyecto a un temporal antes de compilar:** rompe las dependencias por ruta.
- **Empaquetar solo con el nombre del pubspec en minúsculas por defecto:** cambiar el nombre en
  silencio mueve el directorio remoto y el proceso; es una decisión del proyecto, por eso es
  un override explícito.

## Consecuencias

- Una API Dart se despliega con el mismo contrato y las mismas garantías que una de Node, y el
  servidor solo necesita pm2 (o systemd) y un disco: ni Dart ni acceso a pub.dev.
- Quien despliega necesita Dart >= 3.8 y `tar` en su máquina; el CI también (el mismo SDK que
  compila la app).
- El binario fija `linux/x64`. Un servidor ARM requeriría un parámetro nuevo
  (`--target-arch=arm64`); hoy no se necesita y no se añade.
- Los tres scripts compartidos tienen más ramas. Las pruebas de contenedor de Node y la de
  Dart (`PublishDartApi.e2e.container.test.sh`) cubren ambos caminos.
- No se probó contra un servidor real en esta decisión: la prueba de contenedor ejecuta los
  scripts reales con pm2 y un ejecutable de prueba, y la compilación cruzada se verificó con el
  SDK local, pero el primer despliegue real debe hacerse con `-Plan` y un entorno de pruebas.
