# Invoke-DartBuild

Compila un CLI Dart a un ejecutable de un solo archivo con `dart compile exe`, un binario por
ambiente. Las razones para no usar `dart build cli` y la comparación con evidencia están en la
[ADR 0029](../../../../docs/adr/0029-invoke-dartbuild-dart-compile-exe.md).

## Uso

Desde la carpeta con `pubspec.yaml`:

```powershell
Invoke-DartBuild -EnvFile .env.uat          # release/ma-uat.exe
Invoke-DartBuild -EnvFile .env.production   # release/ma.exe
Invoke-DartBuild -EnvFile .env.dev          # release/ma-dev.exe
Invoke-DartBuild -EnvFile .env.production -TargetOs linux -TargetArch x64   # release/ma (ELF)
Invoke-DartBuild                            # release/<name del pubspec>.exe, sin defines
```

| Parámetro | Por omisión | Qué hace |
|---|---|---|
| `-EnvFile` | — | Sus claves, salvo las `MACSS_*`, llegan como `-DCLAVE=valor` (`String.fromEnvironment`). |
| `-Name` | clave `*BINARY_NAME` o `name` del pubspec | Nombre del binario sin extensión. |
| `-Target` | `bin/<paquete>.dart` o el único `.dart` de `bin/` | Entrypoint. |
| `-OutputDir` | `release` | Carpeta del binario. |
| `-TargetOs` | el del equipo | `linux`, `windows` o `macos`. Dart solo compila de forma cruzada hacia Linux. |
| `-TargetArch` | el del equipo | `arm`, `arm64`, `ia32`, `riscv32`, `riscv64`, `x64`. Requiere `-TargetOs`. |

Devuelve un objeto con `Path`, `Name`, `TargetOs`, `TargetArch`, `Defines` (solo nombres) y
`SizeBytes`, para encadenar la instalación:

```powershell
$bin = Invoke-DartBuild -EnvFile .env.uat
Copy-Item $bin.Path <carpeta-en-el-PATH>
```

## El env file

Sin secretos: todo lo que entra al binario se puede leer descompilándolo (las claves con `KEY`,
`SECRET` o `PASSWORD` en el nombre producen un aviso). Para `ma`:

```dotenv
# .env.uat
MA_FLAVOR=uat
MA_API_BASE=https://<host-uat>/api/v1
MA_BINARY_NAME=ma-uat
```

**Nombre del binario.** La clave que termina en `BINARY_NAME` (`MA_BINARY_NAME`,
`SKILLWIRE_BINARY_NAME`, o `BINARY_NAME` a secas) da el nombre; la extensión `.exe` la agrega el
cmdlet si el destino es Windows. La clave también llega al binario, así que el CLI puede mostrar
su propio nombre en la ayuda. Falla si hay dos claves, si está vacía o si `-Name` no coincide.

**Contrato.** Si el proyecto tiene `.env.example`, cada clave que no sea `MACSS_*` tiene que llegar
con valor; si no, falla antes de compilar (como `Invoke-FlutterBuild`, ADR 0018 §8). Sin esa
comprobación, un `String.fromEnvironment` sin define compila como `''` y nada lo señala.

**Comas.** Un valor con coma es un error: `dart compile exe` parte cada `-D` en las comas y el
valor llegaría truncado.

## Salida

```text
Paquete: mesaayuda_cli 0.1.0
Env file: C:\...\code\cli\.env.uat
Defines: MA_API_BASE, MA_BINARY_NAME, MA_FLAVOR
Entrypoint: bin/mesaayuda_cli.dart -> C:\...\code\cli\release\ma-uat.exe (windows)
dart pub get...
dart compile exe...
Binario generado: C:\...\code\cli\release\ma-uat.exe (5.8 MB)
```

## Límites

- Un proyecto (o una dependencia) con build hooks no compila: `dart compile exe` falla con
  «'dart compile' does not support build hooks, use 'dart build' instead.». `dart build cli` los
  soporta pero no acepta defines (Dart 3.11); ver la ADR 0029.
- Requiere el SDK de Dart en el `PATH`; la compilación cruzada, Dart >= 3.8.
