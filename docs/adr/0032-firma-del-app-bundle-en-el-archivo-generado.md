# ADR 0032: Invoke-FlutterBuild comprueba la firma del App Bundle en el archivo generado

**Estado:** Propuesto (2026-12-29)

**Relacionada con:** ADR 0018 (env file, dart-defines y flavor), ADR 0028 (`Publish-AppGoogle`
recibe el `.aab` ya firmado), issue #195.

## Contexto

`Invoke-FlutterBuild -AppBundle` compila el bundle que después publica `Publish-AppGoogle`. La firma
la configura el proyecto en Gradle, normalmente con `android/key.properties`, que no se versiona.

Un proyecto creado con `flutter create` firma el release con la clave de debug, y muchos proyectos
conservan ese respaldo para cuando falta `key.properties`. En los dos casos `flutter build appbundle`
termina con código 0 y sin aviso, y Google Play rechaza el archivo recién al subirlo.

## Decisión

### 1. Se comprueba el archivo, no la configuración ni la salida del build

Buscar `key.properties` solo probaría que el archivo existe, no que Gradle lo use, y cada proyecto
puede leer la clave de otro lugar. El certificado del `.aab` dice con qué quedó firmado,
cualquiera que sea la configuración.

### 2. El certificado se lee con `keytool -printcert -rfc -jarfile`

`keytool` viene con el JDK, que todo build de Android necesita. Se leen los certificados en PEM
(`-rfc`) y de ahí el sujeto, porque el texto `Owner: ...` sale traducido al idioma del equipo.
Se busca en `JAVA_HOME` y después en el `PATH`.

Es un certificado de debug si su nombre común es exactamente `Android Debug`, el que usan las
herramientas de Android al crear `debug.keystore`.

### 3. Lo que no se puede comprobar falla

| Caso | Resultado |
|---|---|
| Firmado con otro certificado | Se acepta y se muestra el sujeto. |
| Firmado con el de debug | Falla y dice qué falta: `android/key.properties` y la clave de subida. |
| Firmado con el de debug y `-AllowDebugSigning` | Se acepta con un aviso. |
| Sin firma | Falla, también con `-AllowDebugSigning`. `keytool` termina con código 0 en este caso. |
| `keytool` no puede leer el archivo | Falla con el mensaje de `keytool`. |
| No se encuentra `keytool` | Falla antes de compilar. |

`-AllowDebugSigning` sirve para comprobar que el proyecto compila donde no está la clave de subida,
por ejemplo en la CI de una PR. Solo admite la firma de debug: la comprobación se hace igual.

### 4. A `release/` solo llega un bundle comprobado

El bundle anterior se borra antes de compilar, en `release/` y en la salida de Gradle para ese
flavor. El nuevo se mueve a `release/` después de comprobar la firma. Si algo falla,
`release/` queda sin bundle y el rechazado se puede revisar en `build/`.

### 5. El cmdlet devuelve la ruta

Con `-AppBundle`, el cmdlet escribe en la salida la ruta absoluta del bundle, y la salida de ese
`flutter build` va a la consola. Así `$aab = Invoke-FlutterBuild -AppBundle ...` sirve para
`Publish-AppGoogle -Bundle $aab`. Los otros modos siguen sin devolver una ruta.

## Alternativas descartadas

- **`jarsigner -verify`.** Comprueba la integridad de cada entrada, pero hay que interpretar su texto,
  que también se traduce. Además, no viene en todos los entornos de ejecución de Java.
- **`apksigner`.** Es para APK y depende de la versión instalada de las build-tools.
- **Comparar con la huella de la clave de subida.** Detectaría también una clave equivocada, pero el
  proyecto tendría que declararla. Google Play ya hace esa comparación al subir.

## Consecuencias

- Un proyecto que firma el release con la clave de debug falla con `-AppBundle` hasta configurar la
  clave de subida o pedir `-AllowDebugSigning`. Es un modo nuevo: el APK no cambia.
- La comprobación no garantiza que la clave sea la registrada en Google Play.
- Cómo llega la clave de subida a la máquina que compila queda fuera de alcance.

## Fuentes

Consultadas el 2026-12-29:

- Ruta de salida del bundle: `findBundleFile` y `getBundleDirectory` en
  <https://github.com/flutter/flutter/blob/stable/packages/flutter_tools/lib/src/android/gradle.dart>
- Firma en Flutter: <https://docs.flutter.dev/deployment/android#sign-the-app>
- Certificado de debug: <https://developer.android.com/studio/publish/app-signing#debug-mode>
- `keytool`: <https://docs.oracle.com/en/java/javase/21/docs/specs/man/keytool.html>
