# New-FlutterFlavorAssets.Tests.ps1
# Lo que genera New-FlutterFlavorAssets desde flavors.json: íconos, strings.xml y ambientes.g.dart.
# Usa System.Drawing de verdad (sin mocks): el runner de CI es Windows.

BeforeAll {
    Import-Module "$PSScriptRoot\..\macss-devops.psd1" -Force
    Add-Type -AssemblyName System.Drawing

    function New-FlavorProject {
        param([string]$Json)
        $dir = Join-Path $TestDrive "app_$([guid]::NewGuid().ToString('N').Substring(0,6))"
        New-Item -ItemType Directory -Path "$dir/android/app/src/main", "$dir/assets/icon" -Force | Out-Null
        Set-Content -Path "$dir/pubspec.yaml" -Value "name: demoapp`nversion: 1.2.3+4" -Encoding UTF8
        Set-Content -Path "$dir/android/app/src/main/AndroidManifest.xml" -Encoding UTF8 -Value (
            '<manifest><application android:label="@string/app_name" android:icon="@mipmap/launcher_icon"></application></manifest>')
        # Ícono de prod: un cuadrado violeta de 512 px.
        $bmp = [System.Drawing.Bitmap]::new(512, 512)
        $g = [System.Drawing.Graphics]::FromImage($bmp); $g.Clear([System.Drawing.Color]::FromArgb(122, 31, 162)); $g.Dispose()
        $bmp.Save("$dir/assets/icon/icon.png", [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
        if (-not $Json) {
            $Json = '{ "nombre": "Demo", "icono": "assets/icon/icon.png", "flavors": {
                "dev": { "etiqueta": "DEV", "color": "#7cc800" },
                "uat": { "etiqueta": "UAT & QA", "color": "#FFB300" } } }'
        }
        Set-Content -Path "$dir/flavors.json" -Value $Json -Encoding UTF8
        return $dir
    }

    function Get-PixelArgb([string]$Path, [int]$X, [int]$Y) {
        $img = [System.Drawing.Bitmap]::FromFile($Path)
        try { return $img.GetPixel($X, $Y).ToArgb() } finally { $img.Dispose() }
    }
}

Describe 'New-FlutterFlavorAssets' {
    It 'genera los 5 mipmaps de cada ambiente con el nombre del ícono del manifest' {
        $app = New-FlavorProject
        New-FlutterFlavorAssets -Path $app 6>$null
        foreach ($f in 'dev', 'uat') {
            foreach ($s in @{ 'mipmap-mdpi' = 48; 'mipmap-hdpi' = 72; 'mipmap-xhdpi' = 96; 'mipmap-xxhdpi' = 144; 'mipmap-xxxhdpi' = 192 }.GetEnumerator()) {
                $png = "$app/android/app/src/$f/res/$($s.Key)/launcher_icon.png"
                Test-Path $png | Should -BeTrue
                $img = [System.Drawing.Image]::FromFile($png)
                try { $img.Width | Should -Be $s.Value; $img.Height | Should -Be $s.Value } finally { $img.Dispose() }
            }
        }
    }

    It 'la etiqueta tiene el color del ambiente, centrada abajo, y el resto es el ícono de prod' {
        $app = New-FlavorProject
        New-FlutterFlavorAssets -Path $app 6>$null
        $preview = "$app/build/flavors/icon_dev.png"
        # Centro horizontal, a la altura de la etiqueta (1024 - 140 - 220/2) pero fuera del texto.
        Get-PixelArgb $preview 512 682 | Should -Be ([System.Drawing.ColorTranslator]::FromHtml('#7CC800').ToArgb())
        # Esquina superior: el ícono de prod intacto.
        Get-PixelArgb $preview 40 40 | Should -Be ([System.Drawing.Color]::FromArgb(122, 31, 162).ToArgb())
        # Esquinas inferiores: libres, para que la máscara del launcher no corte la etiqueta.
        Get-PixelArgb $preview 60 980 | Should -Be ([System.Drawing.Color]::FromArgb(122, 31, 162).ToArgb())
        Get-PixelArgb $preview 964 980 | Should -Be ([System.Drawing.Color]::FromArgb(122, 31, 162).ToArgb())
    }

    It 'escribe el nombre visible "<nombre> <etiqueta>", escapado para XML' {
        $app = New-FlavorProject
        New-FlutterFlavorAssets -Path $app 6>$null
        $xml = [xml](Get-Content "$app/android/app/src/uat/res/values/strings.xml" -Raw)
        $xml.resources.string.name | Should -Be 'app_name'
        $xml.resources.string.'#text' | Should -Be 'Demo UAT & QA'
    }

    It 'genera ambientes.g.dart con prod, los ambientes y sus colores en mayúsculas' {
        $app = New-FlavorProject
        New-FlutterFlavorAssets -Path $app 6>$null
        $dart = Get-Content "$app/lib/app/ambientes.g.dart" -Raw
        $dart | Should -Match "const ambientesValidos = \{'prod', 'dev', 'uat'\};"
        $dart | Should -Match "'dev': Color\(0xFF7CC800\),"
        $dart | Should -Match "'uat': Color\(0xFFFFB300\),"
        $dart | Should -Not -Match "`r"
    }

    It 'respeta la ruta de la clave opcional "dart"' {
        $app = New-FlavorProject -Json '{ "nombre": "Demo", "icono": "assets/icon/icon.png", "dart": "lib/ambientes.g.dart",
            "flavors": { "dev": { "etiqueta": "DEV", "color": "#7CC800" } } }'
        New-FlutterFlavorAssets -Path $app 6>$null
        Test-Path "$app/lib/ambientes.g.dart" | Should -BeTrue
        Test-Path "$app/lib/app/ambientes.g.dart" | Should -BeFalse
    }

    It 'una etiqueta larga se achica y sigue dentro del ícono' {
        $app = New-FlavorProject -Json '{ "nombre": "Demo", "icono": "assets/icon/icon.png",
            "flavors": { "capacitacion": { "etiqueta": "CAPACITACION", "color": "#29B6F6" } } }'
        New-FlutterFlavorAssets -Path $app 6>$null
        $preview = "$app/build/flavors/icon_capacitacion.png"
        # Los bordes izquierdo y derecho a la altura de la etiqueta siguen siendo el ícono de prod.
        Get-PixelArgb $preview 100 774 | Should -Be ([System.Drawing.Color]::FromArgb(122, 31, 162).ToArgb())
        Get-PixelArgb $preview 924 774 | Should -Be ([System.Drawing.Color]::FromArgb(122, 31, 162).ToArgb())
    }

    It 'rechaza nombres de ambiente inválidos, prod y colores mal escritos' -TestCases @(
        @{ Flavors = '"u-at": { "etiqueta": "UAT", "color": "#FFB300" }'; Expected = "*inválido 'u-at'*" }
        @{ Flavors = '"Uat": { "etiqueta": "UAT", "color": "#FFB300" }'; Expected = "*inválido 'Uat'*" }
        @{ Flavors = '"prod": { "etiqueta": "PROD", "color": "#FFB300" }'; Expected = "*'prod' no va en flavors*" }
        @{ Flavors = '"uat": { "etiqueta": "UAT", "color": "naranja" }'; Expected = '*#RRGGBB*' }
        @{ Flavors = '"uat": { "color": "#FFB300" }'; Expected = "*le falta 'etiqueta'*" }
    ) {
        param($Flavors, $Expected)
        $app = New-FlavorProject -Json "{ `"nombre`": `"Demo`", `"icono`": `"assets/icon/icon.png`", `"flavors`": { $Flavors } }"
        { New-FlutterFlavorAssets -Path $app 6>$null } | Should -Throw $Expected
        Test-Path "$app/android/app/src" | Should -BeTrue   # no generó nada antes de fallar
        @(Get-ChildItem "$app/android/app/src" -Directory).Name | Should -Be 'main'
    }

    It 'falla si no hay flavors.json' {
        $app = New-FlavorProject
        Remove-Item "$app/flavors.json"
        { New-FlutterFlavorAssets -Path $app 6>$null } | Should -Throw '*flavors.json*'
    }

    It 'avisa por carpetas de ambientes que ya no están en flavors.json y por el ícono adaptativo' {
        $app = New-FlavorProject
        New-Item -ItemType Directory "$app/android/app/src/viejo", "$app/android/app/src/main/res/mipmap-anydpi-v26" -Force | Out-Null
        New-FlutterFlavorAssets -Path $app -WarningVariable w -WarningAction SilentlyContinue 6>$null
        ($w -join "`n") | Should -BeLike '*src/viejo no está en flavors.json*'
        ($w -join "`n") | Should -BeLike '*ícono adaptativo*'
    }

    It 'es idempotente: ejecutarlo dos veces deja los mismos archivos' {
        $app = New-FlavorProject
        New-FlutterFlavorAssets -Path $app 6>$null
        $first = Get-FileHash "$app/android/app/src/dev/res/mipmap-xxxhdpi/launcher_icon.png", "$app/lib/app/ambientes.g.dart"
        New-FlutterFlavorAssets -Path $app 6>$null
        $second = Get-FileHash "$app/android/app/src/dev/res/mipmap-xxxhdpi/launcher_icon.png", "$app/lib/app/ambientes.g.dart"
        $second.Hash | Should -Be $first.Hash
    }
}
