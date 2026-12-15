# FirebaseHostingHelpers.Tests.ps1
# ADR 0021: lógica de Publish-FirebaseHosting. Sin gcloud, sin flutter, sin firebase, sin red.
# Cubre el destino del env file, firebase.json y .firebaserc, los dart-defines, la marca de la
# release, la decisión de "sin cambios", los argumentos de flutter y firebase, las credenciales
# de la CLI y la verificación.

BeforeAll {
    Get-Module 'macss-devops' -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force

    function New-FhFixture {
        param(
            [string]$FirebaseJson = '{ "hosting": [ { "target": "web", "public": "build/web" } ] }',
            [string]$Firebaserc = '{ "projects": { "default": "mi-proyecto" }, "targets": { "mi-proyecto": { "hosting": { "web": ["mi-sitio"] } } } }',
            [string[]]$Skip = @()
        )
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("fh-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir | Out-Null
        if ('pubspec.yaml' -notin $Skip) { Set-Content -LiteralPath (Join-Path $dir 'pubspec.yaml') -Value "name: mi_app`nversion: 1.4.2+3" }
        if ('firebase.json' -notin $Skip) { Set-Content -LiteralPath (Join-Path $dir 'firebase.json') -Value $FirebaseJson }
        if ('.firebaserc' -notin $Skip) { Set-Content -LiteralPath (Join-Path $dir '.firebaserc') -Value $Firebaserc }
        return $dir
    }

    function Read-FhConfig {
        param([string]$Dir, [string]$Target = 'web', [string]$Project = 'mi-proyecto')
        InModuleScope macss-devops -Parameters @{ D = $Dir; T = $Target; P = $Project } {
            param($D, $T, $P) Read-FirebaseHostingConfig -Target $T -Project $P -Path $D
        }
    }
}

AfterAll {
    Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'fh-test-*' -Directory -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Resolve-FirebaseHostingTarget' {

    It 'lee proyecto, target y cuenta del env file' {
        $t = InModuleScope macss-devops {
            Resolve-FirebaseHostingTarget -EnvFile '.env' -EnvVars @{
                GCP_PROJECT = 'mi-proyecto'; FIREBASE_HOSTING_TARGET = 'web'; DEPLOY_SERVICE_ACCOUNT = 'despliegue@mi-proyecto.iam.gserviceaccount.com'
            }
        }
        $t.Project | Should -Be 'mi-proyecto'
        $t.Target | Should -Be 'web'
        $t.ServiceAccount | Should -Be 'despliegue@mi-proyecto.iam.gserviceaccount.com'
    }

    It 'DEPLOY_SERVICE_ACCOUNT es opcional: sin ella no se suplanta' {
        $t = InModuleScope macss-devops { Resolve-FirebaseHostingTarget -EnvFile '.env' -EnvVars @{ GCP_PROJECT = 'p'; FIREBASE_HOSTING_TARGET = 'web' } }
        $t.ServiceAccount | Should -BeNullOrEmpty
    }

    It 'falla nombrando la clave obligatoria <Key> sin mostrar valores' -ForEach @(
        @{ Key = 'GCP_PROJECT'; Vars = @{ FIREBASE_HOSTING_TARGET = 'valor-secreto' } }
        @{ Key = 'FIREBASE_HOSTING_TARGET'; Vars = @{ GCP_PROJECT = 'valor-secreto' } }
        @{ Key = 'GCP_PROJECT'; Vars = @{ GCP_PROJECT = '  '; FIREBASE_HOSTING_TARGET = 'web' } }
    ) {
        $err = $null
        try { InModuleScope macss-devops -Parameters @{ V = $Vars } { param($V) Resolve-FirebaseHostingTarget -EnvFile '.env.production' -EnvVars $V } }
        catch { $err = $_.Exception.Message }
        $err | Should -BeLike "*'.env.production' no define $Key*"
        $err | Should -Not -BeLike '*valor-secreto*'
    }
}

Describe 'Read-FirebaseHostingConfig' {

    It 'resuelve el sitio del target desde .firebaserc para el proyecto del env file' {
        $c = Read-FhConfig (New-FhFixture)
        $c.Site | Should -Be 'mi-sitio'
        $c.Only | Should -Be 'hosting:web'
    }

    It 'acepta una entrada con site en vez de target' {
        $c = Read-FhConfig (New-FhFixture -FirebaseJson '{ "hosting": { "site": "mi-sitio", "public": "build/web" } }') -Target 'mi-sitio'
        $c.Site | Should -Be 'mi-sitio'
        $c.Only | Should -Be 'hosting:mi-sitio'
    }

    It 'elige la entrada del target entre varias' {
        $json = '{ "hosting": [ { "target": "admin", "public": "admin/build" }, { "target": "web", "public": "./build/web/" } ] }'
        $rc = '{ "targets": { "mi-proyecto": { "hosting": { "web": ["mi-sitio"], "admin": ["otro-sitio"] } } } }'
        $c = Read-FhConfig (New-FhFixture -FirebaseJson $json -Firebaserc $rc)
        $c.Site | Should -Be 'mi-sitio'
    }

    It "falla nombrando '<Missing>' si no existe" -ForEach @(
        @{ Missing = 'pubspec.yaml' }, @{ Missing = 'firebase.json' }, @{ Missing = '.firebaserc' }
    ) {
        { Read-FhConfig (New-FhFixture -Skip $Missing) } | Should -Throw "*No se encontró '$Missing'*"
    }

    It 'falla si firebase.json no tiene el target' {
        { Read-FhConfig (New-FhFixture) -Target 'otro' } | Should -Throw "*target o site 'otro'*"
    }

    It 'falla si .firebaserc no asocia el target en ese proyecto' {
        { Read-FhConfig (New-FhFixture) -Project 'otro-proyecto' } | Should -Throw '*no asocia el target*'
    }

    It 'falla si el target apunta a varios sitios (publicaría otros sitios)' {
        $rc = '{ "targets": { "mi-proyecto": { "hosting": { "web": ["mi-sitio", "otro-sitio"] } } } }'
        { Read-FhConfig (New-FhFixture -Firebaserc $rc) } | Should -Throw '*2 sitios*'
    }

    It 'falla si la entrada no publica build/web' {
        { Read-FhConfig (New-FhFixture -FirebaseJson '{ "hosting": [ { "target": "web", "public": "public" } ] }') } |
            Should -Throw "*publica 'public'*build/web*"
    }

    It 'no modifica firebase.json ni .firebaserc' {
        $dir = New-FhFixture
        $before = (Get-FileHash (Join-Path $dir 'firebase.json')).Hash + (Get-FileHash (Join-Path $dir '.firebaserc')).Hash
        Read-FhConfig $dir | Out-Null
        $after = (Get-FileHash (Join-Path $dir 'firebase.json')).Hash + (Get-FileHash (Join-Path $dir '.firebaserc')).Hash
        $after | Should -Be $before
    }
}

Describe 'Assert-FirebaseHostingTools' {

    It 'falla nombrando la herramienta que falta' {
        InModuleScope macss-devops {
            Mock Find-MacssTool { $Name -ne 'firebase' }
            { Assert-FirebaseHostingTools } | Should -Throw '*Falta en el PATH: firebase.*'
        }
    }

    It 'nombra todas las que faltan' {
        InModuleScope macss-devops {
            Mock Find-MacssTool { $false }
            { Assert-FirebaseHostingTools } | Should -Throw '*flutter, firebase, gcloud*'
        }
    }

    It 'no falla si están todas' {
        InModuleScope macss-devops {
            Mock Find-MacssTool { $true }
            { Assert-FirebaseHostingTools } | Should -Not -Throw
        }
    }
}

Describe 'Dart-defines y huella' {

    It 'quita las claves de despliegue y deja las de la app' {
        $d = InModuleScope macss-devops {
            $all = [ordered]@{ API_URL = 'https://api.example.test'; DEPLOY_SERVICE_ACCOUNT = 'x'; FIREBASE_HOSTING_TARGET = 'web'; GCP_PROJECT = 'p'; MACSS_FLUTTER_FLAVOR = 'prod' }
            Get-FirebaseHostingDefines -Defines $all
        }
        @($d.Keys) | Should -Be @('API_URL', 'MACSS_FLUTTER_FLAVOR')
    }

    It 'la huella cambia con un valor y no depende del orden' {
        InModuleScope macss-devops {
            $a = Get-FirebaseHostingConfigHash -Defines ([ordered]@{ A = '1'; B = '2' })
            $b = Get-FirebaseHostingConfigHash -Defines ([ordered]@{ B = '2'; A = '1' })
            $c = Get-FirebaseHostingConfigHash -Defines ([ordered]@{ A = '1'; B = '3' })
            $a | Should -Be $b
            $a | Should -Not -Be $c
            $a | Should -Match '^[0-9a-f]{6}$'
        }
    }

    It 'la huella de cero defines es estable' {
        InModuleScope macss-devops {
            (Get-FirebaseHostingConfigHash -Defines ([ordered]@{})) | Should -Match '^[0-9a-f]{6}$'
        }
    }
}

Describe 'Marca de la release' {

    It 'ida y vuelta' {
        InModuleScope macss-devops {
            $m = New-FirebaseHostingMarker -Version '1.4.2' -Commit '3f9a1c2' -Config 'a1b2c3'
            $m | Should -Be 'macss-devops version=1.4.2 commit=3f9a1c2 config=a1b2c3'
            $p = ConvertFrom-FirebaseHostingMarker -Message $m
            $p.Version | Should -Be '1.4.2'
            $p.Commit | Should -Be '3f9a1c2'
            $p.Config | Should -Be 'a1b2c3'
        }
    }

    It 'reconoce un commit con cambios sin commit' {
        InModuleScope macss-devops {
            (ConvertFrom-FirebaseHostingMarker -Message 'macss-devops version=1.0.0 commit=3f9a1c2-dirty-0a1b2c3d config=a1b2c3').Commit |
                Should -Be '3f9a1c2-dirty-0a1b2c3d'
        }
    }

    It 'devuelve $null para un mensaje sin marca (<Name>)' -ForEach @(
        @{ Name = 'vacío'; Message = '' }
        @{ Name = 'nulo'; Message = $null }
        @{ Name = 'a mano'; Message = 'arreglo del menú' }
    ) {
        InModuleScope macss-devops -Parameters @{ M = $Message } { param($M) ConvertFrom-FirebaseHostingMarker -Message $M } | Should -BeNullOrEmpty
    }
}

Describe 'ConvertFrom-FirebaseHostingChannel (versión publicada)' {

    It 'sin release: sin versión conocida y sin error' {
        $live = InModuleScope macss-devops { ConvertFrom-FirebaseHostingChannel -Site 'mi-sitio' -Channel @{ url = 'https://mi-sitio.web.app' } }
        $live.Version | Should -BeNullOrEmpty
        $live.Source | Should -BeNullOrEmpty
        $live.Url | Should -Be 'https://mi-sitio.web.app'
    }

    It 'sin canal usa la URL por omisión del sitio' {
        (InModuleScope macss-devops { ConvertFrom-FirebaseHostingChannel -Site 'mi-sitio' -Channel $null }).Url | Should -Be 'https://mi-sitio.web.app'
    }

    It 'con marca: versión, commit, huella y versión de Hosting' {
        $live = InModuleScope macss-devops {
            ConvertFrom-FirebaseHostingChannel -Site 'mi-sitio' -Channel @{
                url     = 'https://mi-sitio.web.app'
                release = @{ message = 'macss-devops version=1.4.2 commit=3f9a1c2 config=a1b2c3'; version = @{ name = 'sites/mi-sitio/versions/abc123' } }
            } -ReadSiteVersion { throw 'no debe leer version.json' }
        }
        $live.Version | Should -Be '1.4.2'
        $live.Commit | Should -Be '3f9a1c2'
        $live.Config | Should -Be 'a1b2c3'
        $live.VersionId | Should -Be 'abc123'
        $live.Source | Should -Be 'release'
    }

    It 'sin marca: la versión sale de version.json y el commit queda desconocido' {
        $live = InModuleScope macss-devops {
            ConvertFrom-FirebaseHostingChannel -Site 'mi-sitio' -Channel @{
                url = 'https://mi-sitio.web.app'; release = @{ message = ''; version = @{ name = 'sites/mi-sitio/versions/abc123' } }
            } -ReadSiteVersion { param($u) if ($u -eq 'https://mi-sitio.web.app') { '1.4.1' } }
        }
        $live.Version | Should -Be '1.4.1'
        $live.Commit | Should -BeNullOrEmpty
        $live.Source | Should -Be 'version.json'
    }

    It 'sin marca y sin version.json: sin versión conocida' {
        $live = InModuleScope macss-devops {
            ConvertFrom-FirebaseHostingChannel -Site 'mi-sitio' -Channel @{ release = @{ message = 'x' } } -ReadSiteVersion { $null }
        }
        $live.Version | Should -BeNullOrEmpty
    }
}

Describe 'Get-FirebaseHostingDecision ("sin cambios")' {

    BeforeAll {
        $script:local = @{ Version = '1.4.2'; Commit = '3f9a1c2'; Config = 'a1b2c3' }
    }

    It 'misma versión, commit y huella: nada' {
        $d = InModuleScope macss-devops -Parameters @{ L = $script:local } { param($L)
            Get-FirebaseHostingDecision -Local $L -Live @{ Version = '1.4.2'; Commit = '3f9a1c2'; Config = 'a1b2c3' } }
        $d.Action | Should -Be 'nada'
    }

    It 'publica cuando <Name>' -ForEach @(
        @{ Name = 'no hay versión conocida'; Live = @{ Version = $null } }
        @{ Name = 'cambia la versión'; Live = @{ Version = '1.4.1'; Commit = '3f9a1c2'; Config = 'a1b2c3' } }
        @{ Name = 'no se conoce el commit'; Live = @{ Version = '1.4.2'; Commit = $null } }
        @{ Name = 'cambia el commit'; Live = @{ Version = '1.4.2'; Commit = '0000000'; Config = 'a1b2c3' } }
        @{ Name = 'cambian los dart-defines'; Live = @{ Version = '1.4.2'; Commit = '3f9a1c2'; Config = 'ffffff' } }
    ) {
        $d = InModuleScope macss-devops -Parameters @{ L = $script:local; V = $Live } { param($L, $V) Get-FirebaseHostingDecision -Local $L -Live $V }
        $d.Action | Should -Be 'publicar'
        $d.Reason | Should -Not -BeNullOrEmpty
    }
}

Describe 'Argumentos de flutter y firebase' {

    It 'flutter build web en modo release con los defines por archivo' {
        InModuleScope macss-devops {
            Get-FlutterWebBuildArguments -DefineFile 'C:\t\d.json' | Should -Be @('build', 'web', '--release', '--dart-define-from-file=C:\t\d.json')
        }
    }

    It 'sin defines no pasa --dart-define-from-file' {
        InModuleScope macss-devops { Get-FlutterWebBuildArguments | Should -Be @('build', 'web', '--release') }
    }

    It 'firebase deploy publica solo el target, en el proyecto, con la marca y sin preguntas' {
        InModuleScope macss-devops {
            Get-FirebaseDeployArguments -Only 'hosting:web' -Project 'mi-proyecto' -Message 'macss-devops version=1 commit=a config=b' |
                Should -Be @('deploy', '--only', 'hosting:web', '--project', 'mi-proyecto', '--message', 'macss-devops version=1 commit=a config=b', '--non-interactive')
        }
    }
}

Describe 'Identidad' {

    Context 'Get-FirebaseAccessToken' {

        It 'suplanta DEPLOY_SERVICE_ACCOUNT si está' {
            InModuleScope macss-devops {
                Mock Invoke-FirebaseGcloud { 'tok' }
                Get-FirebaseAccessToken -ServiceAccount 'sa@p.iam.gserviceaccount.com' | Should -Be 'tok'
                Should -Invoke Invoke-FirebaseGcloud -Times 1 -ParameterFilter {
                    ($Arguments -join ' ') -eq 'auth print-access-token --impersonate-service-account=sa@p.iam.gserviceaccount.com'
                }
            }
        }

        It 'sin cuenta usa la sesión actual' {
            InModuleScope macss-devops {
                Mock Invoke-FirebaseGcloud { 'tok' }
                Get-FirebaseAccessToken | Out-Null
                Should -Invoke Invoke-FirebaseGcloud -Times 1 -ParameterFilter { ($Arguments -join ' ') -eq 'auth print-access-token' }
            }
        }

        It 'falla con un mensaje que no incluye el token ni la cuenta' {
            InModuleScope macss-devops {
                Mock Invoke-FirebaseGcloud { $null }
                { Get-FirebaseAccessToken -ServiceAccount 'sa@p.iam.gserviceaccount.com' } | Should -Throw '*DEPLOY_SERVICE_ACCOUNT*'
                try { Get-FirebaseAccessToken -ServiceAccount 'sa@p.iam.gserviceaccount.com' } catch { $_.Exception.Message | Should -Not -BeLike '*sa@p*' }
            }
        }
    }

    Context 'Get-FirebaseHostingChannel' {

        It 'lee el canal live con el token; con cuenta suplantada no declara proyecto de cuota' {
            InModuleScope macss-devops {
                Mock Invoke-FirebaseHttp { @{ StatusCode = 200; Content = '{"url":"https://mi-sitio.web.app"}' } }
                (Get-FirebaseHostingChannel -Project 'mi-proyecto' -Site 'mi-sitio' -Token 'tok' -ServiceAccount 'sa@x').url | Should -Be 'https://mi-sitio.web.app'
                Should -Invoke Invoke-FirebaseHttp -Times 1 -ParameterFilter {
                    $Uri -eq 'https://firebasehosting.googleapis.com/v1beta1/projects/mi-proyecto/sites/mi-sitio/channels/live' -and
                    $Headers.Authorization -eq 'Bearer tok' -and -not $Headers.ContainsKey('x-goog-user-project')
                }
            }
        }

        It 'sin cuenta declara el proyecto del env file como proyecto de cuota' {
            InModuleScope macss-devops {
                Mock Invoke-FirebaseHttp { @{ StatusCode = 200; Content = '{}' } }
                Get-FirebaseHostingChannel -Project 'mi-proyecto' -Site 'mi-sitio' -Token 'tok' | Out-Null
                Should -Invoke Invoke-FirebaseHttp -Times 1 -ParameterFilter { $Headers['x-goog-user-project'] -eq 'mi-proyecto' }
            }
        }

        It 'HTTP <Code> falla con un mensaje que no incluye el token' -ForEach @(
            @{ Code = 403; Like = '*roles/firebasehosting.admin*' }
            @{ Code = 404; Like = "*'mi-sitio' no existe*" }
            @{ Code = 500; Like = '*HTTP 500*' }
        ) {
            InModuleScope macss-devops -Parameters @{ C = $Code; L = $Like } { param($C, $L)
                Mock Invoke-FirebaseHttp { @{ StatusCode = $C; Content = 'detalle' } }
                $err = $null
                try { Get-FirebaseHostingChannel -Project 'mi-proyecto' -Site 'mi-sitio' -Token 'tok-secreto' } catch { $err = $_.Exception.Message }
                $err | Should -BeLike $L
                $err | Should -Not -BeLike '*tok-secreto*'
            }
        }
    }

    Context 'Resolve-FirebaseAdcSource' {

        BeforeEach { $script:savedAdc = $env:GOOGLE_APPLICATION_CREDENTIALS; $script:savedAppData = $env:APPDATA; $script:savedHome = $env:HOME }
        AfterEach { $env:GOOGLE_APPLICATION_CREDENTIALS = $script:savedAdc; $env:APPDATA = $script:savedAppData; $env:HOME = $script:savedHome }

        It 'usa GOOGLE_APPLICATION_CREDENTIALS si está (CI con identidad federada)' {
            $f = Join-Path (New-FhFixture) 'cred.json'
            Set-Content -LiteralPath $f -Value '{"type":"external_account"}'
            $env:GOOGLE_APPLICATION_CREDENTIALS = $f
            InModuleScope macss-devops { Resolve-FirebaseAdcSource } | Should -Be $f
        }

        It 'falla si GOOGLE_APPLICATION_CREDENTIALS apunta a un archivo que no existe' {
            $env:GOOGLE_APPLICATION_CREDENTIALS = Join-Path ([IO.Path]::GetTempPath()) 'no-existe-fh.json'
            { InModuleScope macss-devops { Resolve-FirebaseAdcSource } } | Should -Throw '*no existe*'
        }

        It 'sin ADC falla indicando gcloud auth application-default login' {
            $empty = New-FhFixture
            $env:GOOGLE_APPLICATION_CREDENTIALS = $null
            $env:APPDATA = $empty
            $env:HOME = $empty
            { InModuleScope macss-devops { Resolve-FirebaseAdcSource } } | Should -Throw '*gcloud auth application-default login*'
        }
    }

    Context 'New-FirebaseCliCredentials' {

        BeforeAll {
            $script:dir = New-FhFixture
            $script:src = Join-Path $script:dir 'source.json'
            Set-Content -LiteralPath $script:src -Value '{"type":"authorized_user","client_id":"c","client_secret":"s","refresh_token":"r"}'
        }

        It 'sin cuenta devuelve las ADC tal cual' {
            InModuleScope macss-devops -Parameters @{ S = $script:src; D = $script:dir } { param($S, $D)
                New-FirebaseCliCredentials -SourcePath $S -Directory $D | Should -Be $S
            }
        }

        It 'con cuenta escribe una suplantación cuyo origen son las ADC' {
            $path = InModuleScope macss-devops -Parameters @{ S = $script:src; D = $script:dir } { param($S, $D)
                New-FirebaseCliCredentials -SourcePath $S -Directory $D -ServiceAccount 'despliegue@mi-proyecto.iam.gserviceaccount.com'
            }
            $path | Should -Not -Be $script:src
            $json = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $json.type | Should -Be 'impersonated_service_account'
            $json.service_account_impersonation_url | Should -Be 'https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/despliegue@mi-proyecto.iam.gserviceaccount.com:generateAccessToken'
            $json.source_credentials.type | Should -Be 'authorized_user'
            $json.source_credentials.refresh_token | Should -Be 'r'
            @($json.delegates).Count | Should -Be 0
        }

        It 'si las ADC ya suplantan esa cuenta, las usa sin envolver' {
            $own = Join-Path $script:dir 'own.json'
            Set-Content -LiteralPath $own -Value '{"type":"impersonated_service_account","service_account_impersonation_url":"https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/sa@p.iam.gserviceaccount.com:generateAccessToken","source_credentials":{}}'
            InModuleScope macss-devops -Parameters @{ S = $own; D = $script:dir } { param($S, $D)
                New-FirebaseCliCredentials -SourcePath $S -Directory $D -ServiceAccount 'sa@p.iam.gserviceaccount.com' | Should -Be $S
            }
        }
    }

    Context 'Invoke-FirebaseCli (sin firebase login ni FIREBASE_TOKEN)' {

        It 'corre con las credenciales dadas, sin FIREBASE_TOKEN y sin la sesión guardada, y restaura el entorno' {
            $env:FIREBASE_TOKEN = 'token-viejo'
            $env:XDG_CONFIG_HOME = $null
            $before = $env:GOOGLE_APPLICATION_CREDENTIALS
            try {
                $seen = InModuleScope macss-devops {
                    $script:fhSeen = $null
                    Mock Invoke-FirebaseProcess {
                        $script:fhSeen = @{ Adc = $env:GOOGLE_APPLICATION_CREDENTIALS; Xdg = $env:XDG_CONFIG_HOME; Token = $env:FIREBASE_TOKEN; Args = $Arguments }
                        @{ ExitCode = 0; Output = @() }
                    }
                    $r = Invoke-FirebaseCli -Arguments @('deploy') -Credentials 'C:\t\adc.json' -ConfigHome 'C:\t\config'
                    $r.ExitCode | Should -Be 0
                    $script:fhSeen
                }
                $seen.Adc | Should -Be 'C:\t\adc.json'
                $seen.Xdg | Should -Be 'C:\t\config'
                $seen.Token | Should -BeNullOrEmpty
                $env:FIREBASE_TOKEN | Should -Be 'token-viejo'
                $env:XDG_CONFIG_HOME | Should -BeNullOrEmpty
                $env:GOOGLE_APPLICATION_CREDENTIALS | Should -Be $before
            }
            finally { $env:FIREBASE_TOKEN = $null }
        }
    }
}

Describe 'Test-FirebaseHostingSite (verificación)' {

    BeforeAll {
        $script:expected = @{ Version = '1.4.2'; Commit = '3f9a1c2'; Config = 'a1b2c3' }
    }

    It 'verifica si la release es la nueva, / responde 200 y version.json declara la versión' {
        InModuleScope macss-devops -Parameters @{ E = $script:expected } { param($E)
            Mock Write-Host {}
            Mock Start-Sleep {}
            Mock Invoke-FirebaseHttp {
                if ($Uri -like '*version.json*') { @{ StatusCode = 200; Content = '{"version":"1.4.2","build_number":"3"}' } }
                else { @{ StatusCode = 200; Content = '<html>' } }
            }
            $f = @(Test-FirebaseHostingSite -Url 'https://mi-sitio.web.app' -Expected $E -ReadLive { @{ Source = 'release'; Version = '1.4.2'; Commit = '3f9a1c2'; Config = 'a1b2c3' } })
            $f.Count | Should -Be 0
        }
    }

    It 'falla si version.json declara otra versión, tras reintentar' {
        InModuleScope macss-devops -Parameters @{ E = $script:expected } { param($E)
            Mock Write-Host {}
            Mock Start-Sleep {}
            Mock Invoke-FirebaseHttp {
                if ($Uri -like '*version.json*') { @{ StatusCode = 200; Content = '{"version":"1.4.1"}' } }
                else { @{ StatusCode = 200; Content = '<html>' } }
            }
            $f = @(Test-FirebaseHostingSite -Url 'https://mi-sitio.web.app' -Expected $E -Attempts 3 -ReadLive { @{ Source = 'release'; Version = '1.4.2'; Commit = '3f9a1c2'; Config = 'a1b2c3' } })
            $f.Count | Should -Be 1
            $f[0] | Should -BeLike "/version.json:*'1.4.1'*"
            Should -Invoke Invoke-FirebaseHttp -Times 3 -ParameterFilter { $Uri -like '*version.json*' }
        }
    }

    It 'falla si el sitio no responde 200 o la release viva no es la nueva' {
        InModuleScope macss-devops -Parameters @{ E = $script:expected } { param($E)
            Mock Write-Host {}
            Mock Start-Sleep {}
            Mock Invoke-FirebaseHttp { @{ StatusCode = 503; Content = '' } }
            $f = @(Test-FirebaseHostingSite -Url 'https://mi-sitio.web.app' -Expected $E -Attempts 1 -ReadLive { @{ Source = 'release'; Version = '1.4.2'; Commit = 'otro'; Config = 'a1b2c3' } })
            $f.Count | Should -Be 3
            ($f -join ';') | Should -BeLike '*release:*'
            ($f -join ';') | Should -BeLike '*/: HTTP 503*'
        }
    }
}

Describe 'Get-FirebaseHostingRollbackHint' {

    It 'da la orden exacta para volver a la versión anterior' {
        InModuleScope macss-devops { Get-FirebaseHostingRollbackHint -Project 'mi-proyecto' -Site 'mi-sitio' -VersionId 'abc123' } |
            Should -BeLike '*firebase hosting:clone mi-sitio@abc123 mi-sitio:live --project mi-proyecto*'
    }

    It 'sin versión anterior lo dice' {
        InModuleScope macss-devops { Get-FirebaseHostingRollbackHint -Project 'p' -Site 's' } | Should -BeLike '*No había una versión publicada*'
    }
}
