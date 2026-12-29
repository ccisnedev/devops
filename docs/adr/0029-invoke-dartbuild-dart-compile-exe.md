# ADR 0029: Invoke-DartBuild compila CLIs Dart con `dart compile exe`, un binario por ambiente

**Estado:** Propuesto (2026-12-28)

**Relacionada con:** ADR 0018 (el env file da los dart-defines, `.env.example` como contrato),
ADR 0022 (`Publish-DartApi` compila APIs con `dart compile exe`).

## Contexto

Los CLIs Dart del responsable (`ma` de mesaayuda, macss, skillwire, inquiry) se compilan a un
ejecutable que se instala en el `PATH`. El de mesaayuda tiene ambientes, como las apps Flutter:
`ma-dev`, `ma-uat` y `ma` (producción) apuntan a APIs distintas y tienen que poder convivir en el
mismo equipo. La URL y el ambiente se leen con `String.fromEnvironment`, así que se fijan al
compilar. `Invoke-FlutterBuild -EnvFile` ya resuelve esto para Flutter; para Dart no había cmdlet.

Dart 3.10 agregó `dart build cli`, que parece el sucesor de `dart compile exe`. Antes de elegir se
compararon los dos con Dart 3.11.5 (stable, `windows_x64`), su `--help`, la documentación de
dart.dev y un proyecto mínimo compilado con cada uno.

## Comparación

| | `dart compile exe` | `dart build cli` |
|---|---|---|
| Estado | Estable. | **Preview**: al ejecutarlo imprime «The `dart build cli` command is in preview at the moment». |
| Defines (`-D` / `--define`) | Sí. Varios `-D` o comas en uno: `-Da=1,b=2`. | **No.** `dart build cli -DMA_FLAVOR=uat` → `Could not find an option with short name "-D"`. Un binario compilado así lee `String.fromEnvironment` como `''`. |
| Build hooks / native assets | No los ejecuta y falla si los hay: «'dart compile' does not support build hooks, use 'dart build' instead.» | Sí: ejecuta los hooks del paquete y de sus dependencias y copia las bibliotecas a `lib/`. |
| Forma de la salida | Un archivo autocontenido. | Carpeta `bundle/bin/<exe>` + `bundle/lib/`. dart.dev: «Deploy the entire `bundle/` directory», «Copying individual executables out of the bundle isn't supported» y la estructura interna «can differ between platforms and SDK versions». |
| Nombre del ejecutable | Se elige con `-o ruta/ma-uat.exe`. | No se elige: sale del entrypoint (`bin/hello_cli.dart` → `bundle/bin/hello_cli.exe`). `-o` solo elige la carpeta. |
| Compilación cruzada | `--target-os=linux` con `--target-arch` `arm`, `arm64`, `riscv64`, `x64` (Linux arm64/x64 desde 3.8; arm y riscv64 desde 3.9). Solo hacia Linux. | No tiene `--target-os` ni `--target-arch`: solo el sistema del equipo. |
| Tamaño (proyecto mínimo) | 6 070 272 bytes (Windows); 6 564 472 (ELF Linux x64). | 6 070 272 bytes, el mismo ejecutable dentro de `bundle/bin/`. |
| Tiempo (proyecto mínimo) | ≈ 2,8 s; cruzado a Linux ≈ 3,3 s. | ≈ 3,1 s. |

Prueba de los defines con `dart compile exe` (el programa imprime `MA_FLAVOR` y `MA_API_BASE`):

```text
-DMA_FLAVOR=uat -DMA_API_BASE=https://uat.example   → flavor=[uat] api=[https://uat.example]
--define=MA_FLAVOR=a,MA_API_BASE=b                  → flavor=[a] api=[b]
-DMA_FLAVOR=a,b                                     → flavor=[a]           (la coma parte el valor)
-DMA_FLAVOR=a=b                                     → flavor=[a=b]
```

Fuentes: <https://dart.dev/tools/dart-compile>, <https://dart.dev/tools/dart-build>,
`dart compile exe --help` y `dart build cli --help` de Dart 3.11.5.

## Decisión

1. **`Invoke-DartBuild` usa `dart compile exe`, sin parámetro para elegir `dart build cli`.** Lo
   que el cmdlet tiene que hacer es fijar los defines del ambiente en el binario, y
   `dart build cli` no puede: un parámetro para usarlo produciría CLIs que apuntan a una API
   vacía. Tampoco da un archivo con el nombre del ambiente ni compila para Linux. Su ventaja, los
   build hooks, no la necesita ninguno de los CLIs actuales; si un proyecto los tiene,
   `dart compile exe` falla con un mensaje que lo dice, y el cmdlet lo muestra. Se revisa cuando
   `dart build cli` salga de preview y acepte defines.
2. **El env file se lee como en `Invoke-FlutterBuild` (ADR 0018).** Cada clave salvo las
   `MACSS_*` llega como `-DCLAVE=valor`; las claves con nombre de secreto avisan; si el proyecto
   tiene `.env.example`, falla antes de compilar si falta una clave o está vacía. Se reutilizan
   `Get-FlutterBuildEnv` y `Test-FlutterEnvContract`.
3. **Un valor con coma es un error.** `dart compile exe` no tiene `--define-from-file`, y parte cada
   `-D` en las comas: el valor llegaría truncado sin error. El mensaje nombra la clave, no el valor.
4. **El nombre del binario sale de la clave del env file que termina en `BINARY_NAME`**
   (`MA_BINARY_NAME`, `SKILLWIRE_BINARY_NAME`, o `BINARY_NAME`), o de `-Name`, o del `name` del
   pubspec, en ese orden. Una clave del env file y no solo un parámetro: el nombre es parte del
   ambiente como la URL, y al llegar también como define el CLI sabe con qué nombre se instaló
   (`ma-uat --help`). Sufijo y no nombre fijo, porque cada CLI conserva su prefijo. No es
   `MACSS_*` porque esas no llegan al binario. Falla si hay dos claves, si la clave está vacía (caer
   al nombre del pubspec le daría a uat el nombre de producción) o si `-Name` no coincide con ella.
5. **La extensión la pone el cmdlet:** `.exe` solo si el destino es Windows. El binario va a
   `release/` (como `Invoke-FlutterBuild`) o a `-OutputDir`, y reemplaza al anterior del mismo
   nombre. Después de compilar se verifica que sea un PE (Windows) o un ELF (Linux).
6. **Compilación cruzada opcional** con `-TargetOs` / `-TargetArch`, que se pasan tal cual a
   `dart compile exe`.
7. **Sin `-Plan` / `-Apply`.** Compilar solo escribe en la carpeta de salida del proyecto, como
   `Invoke-FlutterBuild`.

La función privada que compila las APIs de `Publish-DartApi` también se llamaba `Invoke-DartBuild`.
Los archivos de `Private/` se cargan después de los de `Functions/`, así que habría reemplazado al
cmdlet. Pasa a llamarse `Invoke-DartApiCompile`.

## Consecuencias

- `Invoke-DartBuild -EnvFile .env.uat` produce `release/ma-uat.exe`; `.env.production`,
  `release/ma.exe`; `.env.dev`, `release/ma-dev.exe`. Los tres conviven.
- Un CLI que dependa de un paquete con build hooks no se puede compilar con este cmdlet hasta que
  `dart build cli` acepte defines.
- Un valor con coma en el env file del CLI hay que expresarlo de otra forma (otro separador).
