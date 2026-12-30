# Invoke-FlutterBuild.Tests.ps1
# Lo que Invoke-FlutterBuild le pasa a `flutter` con y sin -EnvFile (ADR 0018). `flutter` se
# simula: el mock registra los argumentos, lee el JSON de defines mientras existe y deja el
# artefacto donde lo dejaria el build real.

BeforeAll {
    Import-Module "$PSScriptRoot\..\macss-devops.psd1" -Force
    # Pester solo simula comandos que existen: en una maquina sin Flutter se define un stub.
    if (-not (Get-Command flutter -ErrorAction SilentlyContinue)) { function global:flutter {} }

    function New-FlutterProject {
        $dir = Join-Path $TestDrive "app_$([guid]::NewGuid().ToString('N').Substring(0,6))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content -Path (Join-Path $dir 'pubspec.yaml') -Value "name: demoapp`nversion: 1.2.3+4" -Encoding UTF8
        return $dir
    }
}

Describe 'Invoke-FlutterBuild' {
    BeforeEach {
        $script:calls = [System.Collections.Generic.List[object]]::new()
        $script:proj = New-FlutterProject
        Push-Location $script:proj

        Mock -ModuleName macss-devops flutter {
            $argList = @($args)
            $defineArg = $argList | Where-Object { "$_" -like '--dart-define-from-file=*' }
            $json = if ($defineArg) { Get-Content ("$defineArg" -replace '^--dart-define-from-file=', '') -Raw | ConvertFrom-Json } else { $null }
            $script:calls.Add([pscustomobject]@{ Args = $argList; Defines = $json; DefineFile = ("$defineArg" -replace '^--dart-define-from-file=', '') })

            $flavorIdx = [array]::IndexOf($argList, '--flavor')
            $flavor = if ($flavorIdx -ge 0) { "-$($argList[$flavorIdx + 1])" } else { '' }
            if ($argList[1] -eq 'apk') {
                $out = 'build/app/outputs/flutter-apk'
                New-Item -ItemType Directory -Path $out -Force | Out-Null
                New-Item -ItemType File -Path "$out/app$flavor-release.apk" -Force | Out-Null
            } elseif ($argList[1] -eq 'web') {
                New-Item -ItemType Directory -Path 'build/web' -Force | Out-Null
                # Marca de que build salio: el APP_ENV con que se compilo.
                Set-Content -Path 'build/web/main.dart.js' -Value "$($json.APP_ENV)"
            }
            $global:LASTEXITCODE = 0
        }
        # No abrir el Explorador durante los tests.
        Mock -ModuleName macss-devops New-Object { throw 'sin GUI' } -ParameterFilter { $ComObject }
    }

    AfterEach { Pop-Location }

    It 'sin -EnvFile compila como siempre: sin defines ni flavor' {
        Invoke-FlutterBuild -Apk 6>$null
        $script:calls | Should -HaveCount 1
        $script:calls[0].Args | Should -Not -Contain '--flavor'
        ($script:calls[0].Args -like '--dart-define-from-file=*') | Should -BeNullOrEmpty
        Test-Path 'release/app_demoapp_v1.2.3.apk' | Should -BeTrue
    }

    It 'con -EnvFile pasa los defines y el flavor (como --flavor y como define), sin las demas MACSS_*' {
        Set-Content -Path '.env.uat' -Encoding UTF8 -Value @(
            'APP_ENV=uat', 'PORTAL_BASE_URL=https://api-uat.example.com',
            'MACSS_FLUTTER_FLAVOR=uat', 'MACSS_DEPLOY_SSH_ALIAS=uat')
        Invoke-FlutterBuild -Apk -EnvFile .env.uat 6>$null

        $call = $script:calls[0]
        $call.Args | Should -Contain '--flavor'
        $call.Args[[array]::IndexOf($call.Args, '--flavor') + 1] | Should -Be 'uat'
        $call.Defines.APP_ENV | Should -Be 'uat'
        $call.Defines.PORTAL_BASE_URL | Should -Be 'https://api-uat.example.com'
        $call.Defines.MACSS_FLUTTER_FLAVOR | Should -Be 'uat'
        $call.Defines.PSObject.Properties.Name | Should -Not -Contain 'MACSS_DEPLOY_SSH_ALIAS'
    }

    It 'el APK con flavor lleva el flavor en el nombre' {
        Set-Content -Path '.env.uat' -Value @('APP_ENV=uat', 'MACSS_FLUTTER_FLAVOR=uat') -Encoding UTF8
        Invoke-FlutterBuild -Apk -EnvFile .env.uat 6>$null
        Test-Path 'release/app_demoapp_v1.2.3_uat.apk' | Should -BeTrue
    }

    It 'borra el JSON temporal de defines al terminar' {
        Set-Content -Path '.env.uat' -Value @('APP_ENV=uat') -Encoding UTF8
        Invoke-FlutterBuild -Apk -EnvFile .env.uat 6>$null
        Test-Path $script:calls[0].DefineFile | Should -BeFalse
    }

    It 'web: pasa los defines pero no el flavor (Flutter web no tiene flavors)' {
        Set-Content -Path '.env.uat' -Value @('APP_ENV=uat', 'MACSS_FLUTTER_FLAVOR=uat') -Encoding UTF8
        Invoke-FlutterBuild -Web -EnvFile .env.uat 6>$null
        $script:calls[0].Args | Should -Not -Contain '--flavor'
        $script:calls[0].Defines.APP_ENV | Should -Be 'uat'
        Test-Path 'release/app_demoapp_v1.2.3_web' | Should -BeTrue
    }

    It 'web: un segundo build con la misma version reemplaza al anterior, no se anida dentro' {
        # Move-Item sobre una carpeta existente metia el build nuevo en ..._web\web y dejaba
        # arriba el anterior: la web de uat quedaba donde se esperaba la de prod.
        Set-Content -Path '.env.uat' -Value @('APP_ENV=uat') -Encoding UTF8
        Set-Content -Path '.env.production' -Value @('APP_ENV=prod') -Encoding UTF8
        Invoke-FlutterBuild -Web -EnvFile .env.uat 6>$null
        Invoke-FlutterBuild -Web -EnvFile .env.production 6>$null

        (Get-Content 'release/app_demoapp_v1.2.3_web/main.dart.js') | Should -Be 'prod'
        Test-Path 'release/app_demoapp_v1.2.3_web/web' | Should -BeFalse
        Test-Path 'build/web' | Should -BeFalse
    }

    It 'sin MACSS_FLUTTER_FLAVOR en un proyecto con flavors, el error lo dice' {
        # Con default-flavor en pubspec.yaml, flutter build apk sin --flavor deja app-dev-release.apk.
        Mock -ModuleName macss-devops flutter {
            New-Item -ItemType Directory -Path 'build/app/outputs/flutter-apk' -Force | Out-Null
            New-Item -ItemType File -Path 'build/app/outputs/flutter-apk/app-dev-release.apk' -Force | Out-Null
            $global:LASTEXITCODE = 0
        }
        Set-Content -Path '.env.uat' -Value @('APP_ENV=uat') -Encoding UTF8
        { Invoke-FlutterBuild -Apk -EnvFile .env.uat 6>$null } |
            Should -Throw '*app-dev-release.apk*declare MACSS_FLUTTER_FLAVOR*'
    }

    It 'avisa si una clave parece un secreto, sin bloquear' {
        Set-Content -Path '.env.uat' -Value @('APP_ENV=uat', 'MAPS_API_KEY=x') -Encoding UTF8
        Invoke-FlutterBuild -Apk -EnvFile .env.uat -WarningVariable w -WarningAction SilentlyContinue 6>$null
        ($w -join "`n") | Should -BeLike '*MAPS_API_KEY*'
        $script:calls | Should -HaveCount 1
    }

    It 'falla antes de compilar si el env file no existe' {
        { Invoke-FlutterBuild -Apk -EnvFile .env.nope 6>$null } | Should -Throw '*.env.nope*'
        $script:calls | Should -HaveCount 0
    }

    It 'falla si flutter build termina con error' {
        Mock -ModuleName macss-devops flutter { $global:LASTEXITCODE = 1 }
        { Invoke-FlutterBuild -Apk 6>$null } | Should -Throw '*flutter build apk*'
    }
}

# ADR 0018 §8: si la app declara variables en .env.example, un build sin ellas no puede compilar.
# String.fromEnvironment sin define devuelve '' y flutter build no falla: el fallo seria silencioso.
Describe 'Invoke-FlutterBuild — contrato .env.example' {
    BeforeEach {
        $script:calls = [System.Collections.Generic.List[object]]::new()
        $script:proj = New-FlutterProject
        Push-Location $script:proj
        Mock -ModuleName macss-devops flutter {
            $script:calls.Add(@($args))
            New-Item -ItemType Directory -Path 'build/app/outputs/flutter-apk' -Force | Out-Null
            New-Item -ItemType File -Path 'build/app/outputs/flutter-apk/app-release.apk' -Force | Out-Null
            New-Item -ItemType Directory -Path 'build/web' -Force | Out-Null
            $global:LASTEXITCODE = 0
        }
        Mock -ModuleName macss-devops New-Object { throw 'sin GUI' } -ParameterFilter { $ComObject }
        Set-Content -Path '.env.example' -Encoding UTF8 -Value @(
            '# URLs del backend', 'API_URL=https://api.example.com', 'ARCHIVOS_URL=', 'MACSS_DEPLOY_SSH_ALIAS=')
    }

    AfterEach { Pop-Location }

    It 'con .env.example y sin -EnvFile falla antes de compilar, nombrando las claves' {
        { Invoke-FlutterBuild -Web 6>$null } | Should -Throw '*API_URL, ARCHIVOS_URL*-EnvFile*'
        $script:calls | Should -HaveCount 0
    }

    It 'falla si al env file le falta una clave del contrato, y la nombra' {
        Set-Content -Path '.env.uat' -Encoding UTF8 -Value @('API_URL=https://uat.example.com')
        { Invoke-FlutterBuild -Web -EnvFile .env.uat 6>$null } | Should -Throw '*Faltan en .env.uat*ARCHIVOS_URL*'
        $script:calls | Should -HaveCount 0
    }

    It 'falla si una clave del contrato esta vacia' {
        Set-Content -Path '.env.uat' -Encoding UTF8 -Value @('API_URL=https://uat.example.com', 'ARCHIVOS_URL=  ')
        { Invoke-FlutterBuild -Web -EnvFile .env.uat 6>$null } | Should -Throw '*vacias en .env.uat*ARCHIVOS_URL*'
        $script:calls | Should -HaveCount 0
    }

    It 'las claves MACSS_* del .env.example no son parte del contrato' {
        Set-Content -Path '.env.uat' -Encoding UTF8 -Value @('API_URL=https://uat.example.com', 'ARCHIVOS_URL=https://f.example.com')
        Invoke-FlutterBuild -Web -EnvFile .env.uat 6>$null
        $script:calls | Should -HaveCount 1
    }

    It 'un .env.example sin claves de la app (solo MACSS_*) no exige -EnvFile' {
        Set-Content -Path '.env.example' -Encoding UTF8 -Value @('MACSS_DEPLOY_SSH_ALIAS=')
        Invoke-FlutterBuild -Web 6>$null
        $script:calls | Should -HaveCount 1
    }
}

# ADR 0032: el App Bundle se comprueba en el archivo generado, antes de llegar a release/.
Describe 'Invoke-FlutterBuild -AppBundle' {
    BeforeEach {
        $script:calls = [System.Collections.Generic.List[object]]::new()
        $script:subject = 'CN=Upload, O=Example'
        $script:flutterExit = 0
        $script:proj = New-FlutterProject
        Push-Location $script:proj

        Mock -ModuleName macss-devops flutter {
            $argList = @($args)
            $defineArg = $argList | Where-Object { "$_" -like '--dart-define-from-file=*' }
            $json = if ($defineArg) { Get-Content ("$defineArg" -replace '^--dart-define-from-file=', '') -Raw | ConvertFrom-Json } else { $null }
            $script:calls.Add([pscustomobject]@{ Args = $argList; Defines = $json })
            'Running Gradle task...'
            $global:LASTEXITCODE = $script:flutterExit
            if ($script:flutterExit -ne 0) { return }

            $flavorIdx = [array]::IndexOf($argList, '--flavor')
            $flavor = if ($flavorIdx -ge 0) { $argList[$flavorIdx + 1] } else { '' }
            $dash = if ($flavor) { "-$flavor" } else { '' }
            $file = switch ($argList[1]) {
                'apk'       { "build/app/outputs/flutter-apk/app$dash-release.apk" }
                'appbundle' { "build/app/outputs/bundle/${flavor}Release/app$dash-release.aab" }
                'web'       { 'build/web/main.dart.js' }
            }
            New-Item -ItemType Directory -Path (Split-Path $file) -Force | Out-Null
            Set-Content -Path $file -Value "build $($script:calls.Count)"
        }
        Mock -ModuleName macss-devops Resolve-Keytool { 'keytool' }
        Mock -ModuleName macss-devops Get-JarSignerSubject { $script:subject }
        Mock -ModuleName macss-devops New-Object { throw 'sin GUI' } -ParameterFilter { $ComObject }
    }

    AfterEach { Pop-Location }

    It 'sin flavor: compila solo el bundle, con los flags del APK, y lo deja en release/' {
        Invoke-FlutterBuild -AppBundle 6>$null | Out-Null
        $script:calls | Should -HaveCount 1
        $script:calls[0].Args -join ' ' |
            Should -Be 'build appbundle --release --obfuscate --split-debug-info=build/debug_info/'
        Test-Path 'release/app_demoapp_v1.2.3.aab' | Should -BeTrue
    }

    It 'con -EnvFile pasa defines y flavor, y el nombre lleva el flavor' {
        Set-Content -Path '.env.uat' -Encoding UTF8 -Value @(
            'APP_ENV=uat', 'MACSS_FLUTTER_FLAVOR=uat', 'MACSS_DEPLOY_SSH_ALIAS=uat')
        Invoke-FlutterBuild -AppBundle -EnvFile .env.uat 6>$null | Out-Null
        $call = $script:calls[0]
        $call.Args[[array]::IndexOf($call.Args, '--flavor') + 1] | Should -Be 'uat'
        $call.Defines.APP_ENV | Should -Be 'uat'
        $call.Defines.MACSS_FLUTTER_FLAVOR | Should -Be 'uat'
        $call.Defines.PSObject.Properties.Name | Should -Not -Contain 'MACSS_DEPLOY_SSH_ALIAS'
        Test-Path 'release/app_demoapp_v1.2.3_uat.aab' | Should -BeTrue
    }

    It 'devuelve solo la ruta absoluta del bundle, sin la salida de flutter' {
        $result = @(Invoke-FlutterBuild -AppBundle 6>$null)
        $result | Should -HaveCount 1
        $result[0] | Should -BeOfType [string]
        $result[0] | Should -Be (Get-Item 'release/app_demoapp_v1.2.3.aab').FullName
    }

    It 'reemplaza el bundle anterior' {
        Invoke-FlutterBuild -AppBundle 6>$null | Out-Null
        Invoke-FlutterBuild -AppBundle 6>$null | Out-Null
        Get-Content 'release/app_demoapp_v1.2.3.aab' | Should -Be 'build 2'
    }

    It 'si flutter falla, falla y no queda el bundle anterior en release/' {
        Invoke-FlutterBuild -AppBundle 6>$null | Out-Null
        $script:flutterExit = 1
        { Invoke-FlutterBuild -AppBundle 6>$null } | Should -Throw '*flutter build appbundle*'
        @(Get-ChildItem release -Filter *.aab) | Should -HaveCount 0
    }

    It 'si falla otra plataforma antes, tampoco queda el bundle anterior' {
        Invoke-FlutterBuild -AppBundle 6>$null | Out-Null
        $script:flutterExit = 1
        { Invoke-FlutterBuild -Apk -AppBundle 6>$null } | Should -Throw '*flutter build apk*'
        @(Get-ChildItem release -Filter *.aab) | Should -HaveCount 0
    }

    It 'no toma un bundle viejo de build/ si el build nuevo dejo otro' {
        # Con default-flavor en pubspec.yaml y sin MACSS_FLUTTER_FLAVOR, el build deja el de dev.
        New-Item -ItemType Directory -Path 'build/app/outputs/bundle/release' -Force | Out-Null
        Set-Content -Path 'build/app/outputs/bundle/release/app-release.aab' -Value 'viejo'
        Mock -ModuleName macss-devops flutter {
            New-Item -ItemType Directory -Path 'build/app/outputs/bundle/devRelease' -Force | Out-Null
            Set-Content -Path 'build/app/outputs/bundle/devRelease/app-dev-release.aab' -Value 'dev'
            $global:LASTEXITCODE = 0
        }
        { Invoke-FlutterBuild -AppBundle 6>$null } | Should -Throw '*app-dev-release.aab*declare MACSS_FLUTTER_FLAVOR*'
        @(Get-ChildItem release -Filter *.aab) | Should -HaveCount 0
    }

    It 'con .env.example y sin -EnvFile falla antes de compilar' {
        Set-Content -Path '.env.example' -Encoding UTF8 -Value 'API_URL='
        { Invoke-FlutterBuild -AppBundle 6>$null } | Should -Throw '*API_URL*-EnvFile*'
        $script:calls | Should -HaveCount 0
    }

    It 'firmado con el certificado de debug: falla y no deja nada en release/' {
        $script:subject = 'C=US, O=Android, CN=Android Debug'
        { Invoke-FlutterBuild -AppBundle 6>$null } | Should -Throw '*android/key.properties*'
        @(Get-ChildItem release -Filter *.aab) | Should -HaveCount 0
    }

    It 'con -AllowDebugSigning acepta el de debug y avisa' {
        $script:subject = 'C=US, O=Android, CN=Android Debug'
        Invoke-FlutterBuild -AppBundle -AllowDebugSigning -WarningVariable w -WarningAction SilentlyContinue 6>$null | Out-Null
        Test-Path 'release/app_demoapp_v1.2.3.aab' | Should -BeTrue
        "$w" | Should -BeLike '*debug*'
    }

    It 'sin firma: falla y no deja nada en release/' {
        Mock -ModuleName macss-devops Get-JarSignerSubject { }
        { Invoke-FlutterBuild -AppBundle 6>$null } | Should -Throw '*no tiene firma*'
        @(Get-ChildItem release -Filter *.aab) | Should -HaveCount 0
    }

    It 'sin keytool falla antes de compilar' {
        Mock -ModuleName macss-devops Resolve-Keytool { throw 'No se encontro keytool' }
        { Invoke-FlutterBuild -AppBundle 6>$null } | Should -Throw '*keytool*'
        $script:calls | Should -HaveCount 0
    }

    It 'se combina con las otras plataformas; -SplitPerAbi solo llega al APK' {
        Set-Content -Path '.env.uat' -Value @('APP_ENV=uat', 'MACSS_FLUTTER_FLAVOR=uat') -Encoding UTF8
        Mock -ModuleName macss-devops Resolve-FlutterApkOutput { 'build/app/outputs/flutter-apk/app-uat-release.apk' }
        $result = @(Invoke-FlutterBuild -Apk -SplitPerAbi -AppBundle -Web -EnvFile .env.uat 6>$null)
        @($script:calls | ForEach-Object { $_.Args[1] }) | Should -Be @('apk', 'appbundle', 'web')
        $script:calls[0].Args | Should -Contain '--split-per-abi'
        $script:calls[1].Args | Should -Not -Contain '--split-per-abi'
        $script:calls[2].Args | Should -Not -Contain '--flavor'
        Test-Path 'release/app_demoapp_v1.2.3_uat.apk' | Should -BeTrue
        Test-Path 'release/app_demoapp_v1.2.3_web' | Should -BeTrue
        $result[-1] | Should -Be (Get-Item 'release/app_demoapp_v1.2.3_uat.aab').FullName
    }

    It '-SplitPerAbi sin -Apk se ignora con un aviso' {
        Invoke-FlutterBuild -AppBundle -SplitPerAbi -WarningVariable w -WarningAction SilentlyContinue 6>$null | Out-Null
        "$w" | Should -BeLike '*-SplitPerAbi*'
        $script:calls | Should -HaveCount 1
        $script:calls[0].Args | Should -Not -Contain '--split-per-abi'
    }

    It '-AllowDebugSigning sin -AppBundle se ignora con un aviso' {
        Invoke-FlutterBuild -Apk -AllowDebugSigning -WarningVariable w -WarningAction SilentlyContinue 6>$null | Out-Null
        "$w" | Should -BeLike '*-AllowDebugSigning*'
    }

    It 'sin switches sigue compilando solo el APK, sin exigir keytool' {
        Invoke-FlutterBuild 6>$null | Out-Null
        @($script:calls | ForEach-Object { $_.Args[1] }) | Should -Be @('apk')
        Should -Invoke -ModuleName macss-devops Resolve-Keytool -Times 0
    }
}
