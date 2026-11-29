<#
.SYNOPSIS
Genera, desde flavors.json, el ícono, el nombre y la lista de ambientes de cada flavor de una app Flutter.

.DESCRIPTION
`flavors.json`, en la raíz de la app Flutter, es la única fuente de los ambientes que se instalan
como app aparte (dev, uat, demo...). prod no va en la lista: es la app de siempre, sin sufijo ni
etiqueta, y su ícono y nombre son los de android/app/src/main.

    {
      "nombre": "Impulsa",
      "icono": "assets/icon/icon.png",
      "flavors": {
        "dev": { "etiqueta": "DEV", "color": "#7CC800" },
        "uat": { "etiqueta": "UAT", "color": "#FFB300" }
      }
    }

Por cada ambiente genera:
  - el ícono: el de prod (`icono`, PNG cuadrado) con una etiqueta del color y texto del ambiente,
    centrada abajo para que la máscara del launcher no la recorte, en
    android/app/src/<ambiente>/res/mipmap-*/<ícono del manifest>.png;
  - el nombre visible "<nombre> <etiqueta>" en android/app/src/<ambiente>/res/values/strings.xml
    (el manifest debe usar android:label="@string/app_name");
  - una vista previa en build/flavors/icon_<ambiente>.png (no se versiona).
Y para Dart, `lib/app/ambientes.g.dart` (o la ruta de la clave opcional `dart`): los ambientes
válidos y el color de la cinta de cada uno.

Gradle debe crear los productFlavors leyendo el mismo flavors.json, así agregar un ambiente es
una línea en el json y volver a ejecutar este cmdlet. Lo generado se versiona: compilar no
depende del cmdlet.

La etiqueta usa assets/fonts/Montserrat-ExtraBold.ttf si la app la tiene; si no, Arial Bold.

Si la app tiene ícono adaptativo (android/app/src/main/res/mipmap-anydpi-v26/<ícono>.xml), que es
el que muestra Android 8+, cada ambiente recibe además su propio <ícono>.xml: el de main con la
etiqueta como una capa más del foreground (drawable-*/<ícono>_etiqueta.png). El fondo y el
foreground de main no cambian. Para Android 7 y anteriores queda el ícono clásico de `icono`.

Requiere Windows: usa System.Drawing (GDI+).

.PARAMETER Path
Raíz de la app Flutter (donde están pubspec.yaml y flavors.json). Por defecto, la carpeta actual.

.EXAMPLE
New-FlutterFlavorAssets
Genera los recursos de los ambientes de flavors.json de la app en la carpeta actual.

.EXAMPLE
New-FlutterFlavorAssets -Path code/app
Lo mismo, para la app de code/app.

.NOTES
Versión: 1.1.0
Autor: @ccisnedev
#>
function New-FlutterFlavorAssets {
    [CmdletBinding()]
    param(
        [string]$Path = '.'
    )

    if (-not ($IsWindows -or $env:OS -eq 'Windows_NT')) {
        throw 'New-FlutterFlavorAssets requiere Windows: dibuja los íconos con System.Drawing (GDI+).'
    }
    Add-Type -AssemblyName System.Drawing

    $appRoot = (Resolve-Path $Path).ProviderPath
    if (-not (Test-Path (Join-Path $appRoot 'pubspec.yaml'))) { throw "$appRoot no es una app Flutter: no tiene pubspec.yaml." }
    $config = Read-FlutterFlavorConfig -AppRoot $appRoot
    $utf8 = [System.Text.UTF8Encoding]::new($false)

    # El ícono que usa la app (android:icon="@mipmap/<nombre>") es el que el flavor reemplaza.
    $manifestPath = Join-Path $appRoot 'android/app/src/main/AndroidManifest.xml'
    if (-not (Test-Path $manifestPath)) { throw "No existe $manifestPath." }
    $manifest = Get-Content $manifestPath -Raw
    if ($manifest -notmatch 'android:icon="@mipmap/([A-Za-z0-9_]+)"') { throw 'No se encontró android:icon="@mipmap/..." en el AndroidManifest.xml.' }
    $iconName = $Matches[1]
    if ($manifest -notmatch 'android:label="@string/app_name"') {
        Write-Warning 'El AndroidManifest.xml no usa android:label="@string/app_name": el nombre de cada ambiente no se verá.'
    }
    # Ícono adaptativo (Android 8+): si main lo tiene, el flavor necesita el suyo; si no, Android
    # mostraría el de main, sin etiqueta, aunque el flavor traiga los PNG clásicos.
    $adaptivePath = Join-Path $appRoot "android/app/src/main/res/mipmap-anydpi-v26/$iconName.xml"
    $adaptiveXml = if (Test-Path $adaptivePath) { [IO.File]::ReadAllText($adaptivePath) } else { $null }
    $labelDrawable = "${iconName}_etiqueta"

    $fonts = [System.Drawing.Text.PrivateFontCollection]::new()
    try {
        $ttf = Join-Path $appRoot 'assets/fonts/Montserrat-ExtraBold.ttf'
        if (Test-Path $ttf) {
            $fonts.AddFontFile($ttf); $family = $fonts.Families[0]; $style = [System.Drawing.FontStyle]::Regular
        } else {
            $family = [System.Drawing.FontFamily]::new('Arial'); $style = [System.Drawing.FontStyle]::Bold
        }

        $preview = Join-Path $appRoot 'build/flavors'
        New-Item -ItemType Directory -Force $preview | Out-Null
        foreach ($f in $config.Flavors) {
            $res = Join-Path $appRoot "android/app/src/$($f.Name)/res"
            $icon = New-FlavorIconBitmap -BaseIcon $config.Icono -Etiqueta $f.Etiqueta -ColorHex $f.Color -Family $family -Style $style
            try {
                foreach ($s in $script:FlavorMipmapSizes.GetEnumerator()) {
                    Save-FlavorIconResized -Source $icon -Pixels $s.Value -Path (Join-Path $res "$($s.Key)/$iconName.png")
                }
                $icon.Save((Join-Path $preview "icon_$($f.Name).png"), [System.Drawing.Imaging.ImageFormat]::Png)
            } finally { $icon.Dispose() }

            if ($adaptiveXml) {
                $capa = New-FlavorAdaptiveLabelBitmap -Etiqueta $f.Etiqueta -ColorHex $f.Color -Family $family -Style $style
                try {
                    foreach ($s in $script:FlavorAdaptiveSizes.GetEnumerator()) {
                        Save-FlavorIconResized -Source $capa -Pixels $s.Value -Path (Join-Path $res "$($s.Key)/$labelDrawable.png")
                    }
                } finally { $capa.Dispose() }
                New-Item -ItemType Directory -Force (Join-Path $res 'mipmap-anydpi-v26') | Out-Null
                [IO.File]::WriteAllText((Join-Path $res "mipmap-anydpi-v26/$iconName.xml"),
                    (ConvertTo-FlavorAdaptiveIconXml -Xml $adaptiveXml -LabelDrawable $labelDrawable), $utf8)
            }

            New-Item -ItemType Directory -Force (Join-Path $res 'values') | Out-Null
            $label = [System.Security.SecurityElement]::Escape("$($config.Nombre) $($f.Etiqueta)")
            [IO.File]::WriteAllText((Join-Path $res 'values/strings.xml'),
                "<?xml version=`"1.0`" encoding=`"utf-8`"?>`n<!-- GENERADO por New-FlutterFlavorAssets (macss-devops) desde flavors.json. No editar a mano. -->`n<resources>`n    <string name=`"app_name`">$label</string>`n</resources>`n", $utf8)
            Write-Host "  $($f.Name) -> $($config.Nombre) $($f.Etiqueta)" -ForegroundColor Green
        }
    } finally { $fonts.Dispose() }

    $dartPath = Join-Path $appRoot $config.Dart
    New-Item -ItemType Directory -Force (Split-Path $dartPath) | Out-Null
    [IO.File]::WriteAllText($dartPath, (ConvertTo-FlavorDart -Flavors $config.Flavors), $utf8)
    Write-Host "  $($config.Dart)" -ForegroundColor Green

    # Carpetas de ambientes que ya no están en flavors.json: Gradle las ignora, pero confunden.
    $conocidos = @('main', 'debug', 'profile', 'release', 'prod', 'test', 'androidTest') + @($config.Flavors.Name)
    Get-ChildItem (Join-Path $appRoot 'android/app/src') -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notin $conocidos } |
        ForEach-Object { Write-Warning "android/app/src/$($_.Name) no está en flavors.json: bórrela si el ambiente ya no existe." }

    Write-Host "Vista previa de los íconos: $preview" -ForegroundColor Cyan
}
