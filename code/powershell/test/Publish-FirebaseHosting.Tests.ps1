# Publish-FirebaseHosting.Tests.ps1
# ADR 0021: el flujo de -Plan y -Apply con gcloud, flutter, firebase y la red simulados.
# Cada prueba corre en un repositorio git temporal con pubspec.yaml, firebase.json,
# .firebaserc y un env file, como el proyecto Flutter real.

BeforeAll {
    Get-Module 'macss-devops' -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force

    $script:secretValue = 'https://api.valor-que-no-se-imprime.test'
    $script:account = 'despliegue@mi-proyecto.iam.gserviceaccount.com'
    $script:token = 'tok-que-no-se-imprime'

    function New-FhProject {
        param([string]$EnvContent)
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("fh-flow-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'pubspec.yaml') -Value "name: mi_app`nversion: 1.4.2+3"
        Set-Content -LiteralPath (Join-Path $dir 'firebase.json') -Value '{ "hosting": [ { "target": "web", "public": "build/web" } ] }'
        Set-Content -LiteralPath (Join-Path $dir '.firebaserc') -Value '{ "projects": { "default": "mi-proyecto" }, "targets": { "mi-proyecto": { "hosting": { "web": ["mi-sitio"] } } } }'
        Set-Content -LiteralPath (Join-Path $dir '.gitignore') -Value ".env*`nbuild/"
        if (-not $EnvContent) {
            $EnvContent = "GCP_PROJECT=mi-proyecto`nFIREBASE_HOSTING_TARGET=web`nDEPLOY_SERVICE_ACCOUNT=$($script:account)`nAPI_URL=$($script:secretValue)"
        }
        Set-Content -LiteralPath (Join-Path $dir '.env.production') -Value $EnvContent
        & git -C $dir init -q 2>$null
        & git -C $dir -c user.email=prueba@example.test -c user.name=prueba add -A 2>$null
        & git -C $dir -c user.email=prueba@example.test -c user.name=prueba commit -q -m inicial 2>$null
        return @{ Dir = $dir; Sha = (& git -C $dir rev-parse --short=7 HEAD).Trim() }
    }

    function Get-FhMarker([string]$Sha, [string]$Version = '1.4.2') {
        $config = InModuleScope macss-devops -Parameters @{ V = $script:secretValue } { param($V)
            Get-FirebaseHostingConfigHash -Defines ([ordered]@{ API_URL = $V }) }
        return "macss-devops version=$Version commit=$Sha config=$config"
    }

    # Estado simulado del sitio: el mensaje de la release viva y la versión de version.json.
    $script:site = @{ Message = $null; VersionId = 'v-anterior'; VersionJson = $null; FollowDeploy = $true; Root = 200 }
    $script:calls = @{ Flutter = @(); Firebase = @(); Defines = $null; FirebaseEnv = $null; Output = [System.Collections.Generic.List[string]]::new() }

    function Set-FhMocks {
        param([int]$FlutterExit = 0, [int]$FirebaseExit = 0, [bool]$Interactive = $false)
        $script:cfg = @{ FlutterExit = $FlutterExit; FirebaseExit = $FirebaseExit; Interactive = $Interactive; Adc = $null }
        $adcFile = Join-Path ([IO.Path]::GetTempPath()) ("fh-flow-adc-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
        $script:cfg.Adc = $adcFile
        Set-Content -LiteralPath $adcFile -Value '{"type":"external_account","audience":"//iam.googleapis.com/x","subject_token_type":"urn:ietf:params:oauth:token-type:jwt","token_url":"https://sts.googleapis.com/v1/token","credential_source":{"file":"x"}}'

        Mock -ModuleName macss-devops Find-MacssTool { $true }
        Mock -ModuleName macss-devops Invoke-FirebaseGcloud { $script:token }
        Mock -ModuleName macss-devops Resolve-FirebaseAdcSource { $script:cfg.Adc }
        Mock -ModuleName macss-devops Start-Sleep {}
        Mock -ModuleName macss-devops Test-MacssInteractive { $script:cfg.Interactive }
        Mock -ModuleName macss-devops Write-Host { $script:calls.Output.Add("$Object") }
        Mock -ModuleName macss-devops Write-Warning { $script:calls.Output.Add("$Message") }
        Mock -ModuleName macss-devops Invoke-FirebaseHttp {
            if ($Uri -like 'https://firebasehosting.googleapis.com/*/channels/live') {
                $channel = @{ url = 'https://mi-sitio.web.app' }
                if ($script:site.Message -or $script:site.VersionId) {
                    $channel.release = @{ message = $script:site.Message; version = @{ name = "sites/mi-sitio/versions/$($script:site.VersionId)" } }
                }
                return @{ StatusCode = 200; Content = ($channel | ConvertTo-Json -Depth 5) }
            }
            if ($Uri -like '*/version.json*') {
                if ($script:site.VersionJson) { return @{ StatusCode = 200; Content = "{`"version`":`"$($script:site.VersionJson)`"}" } }
                return @{ StatusCode = 404; Content = '' }
            }
            return @{ StatusCode = $script:site.Root; Content = '<html></html>' }
        }
        Mock -ModuleName macss-devops Invoke-FlutterProcess {
            $script:calls.Flutter += , $Arguments
            $file = @($Arguments | Where-Object { $_ -like '--dart-define-from-file=*' }) | Select-Object -First 1
            if ($file) { $script:calls.Defines = Get-Content -LiteralPath ($file -replace '^--dart-define-from-file=', '') -Raw | ConvertFrom-Json -AsHashtable }
            if ($script:cfg.FlutterExit -eq 0) {
                $out = Join-Path (Get-Location).ProviderPath 'build/web'
                New-Item -ItemType Directory -Path $out -Force | Out-Null
                Set-Content -LiteralPath (Join-Path $out 'index.html') -Value '<html></html>'
                Set-Content -LiteralPath (Join-Path $out 'version.json') -Value '{"version":"1.4.2","build_number":"3"}'
            }
            return @{ ExitCode = $script:cfg.FlutterExit; Output = @('salida de flutter') }
        }
        Mock -ModuleName macss-devops Invoke-FirebaseProcess {
            $script:calls.Firebase += , $Arguments
            $adcPath = $env:GOOGLE_APPLICATION_CREDENTIALS
            $script:calls.FirebaseEnv = @{
                Adc   = $adcPath
                Json  = if ($adcPath -and (Test-Path -LiteralPath $adcPath)) { Get-Content -LiteralPath $adcPath -Raw | ConvertFrom-Json } else { $null }
                Xdg   = $env:XDG_CONFIG_HOME
                Token = $env:FIREBASE_TOKEN
            }
            if ($script:cfg.FirebaseExit -eq 0 -and $script:site.FollowDeploy) {
                $i = [array]::IndexOf($Arguments, '--message')
                $script:site.Message = $Arguments[$i + 1]
                $script:site.VersionId = 'v-nueva'
                $script:site.VersionJson = '1.4.2'
            }
            return @{ ExitCode = $script:cfg.FirebaseExit; Output = @() }
        }
    }

    function Reset-FhState {
    $script:site.Message = $null
    $script:site.VersionId = $null
    $script:site.VersionJson = $null
    $script:site.FollowDeploy = $true
    $script:site.Root = 200
    $script:calls.Flutter = @()
    $script:calls.Firebase = @()
    $script:calls.Defines = $null
    $script:calls.FirebaseEnv = $null
    $script:calls.Output.Clear()
    $env:FIREBASE_TOKEN = 'token-heredado'
    }

    function Invoke-Fh {
        param([string]$Dir, [hashtable]$Params)
        Push-Location $Dir
        try { Publish-FirebaseHosting @Params }
        finally { Pop-Location }
    }
}


AfterAll {
    Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'fh-flow-*' -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Publish-FirebaseHosting -Plan' {

    BeforeEach { Reset-FhState }
    AfterEach { $env:FIREBASE_TOKEN = $null }

    It 'sitio sin despliegue previo: sin versión conocida, sin error, sin compilar ni publicar' {
        $p = New-FhProject
        Set-FhMocks
        { Invoke-Fh $p.Dir @{ Plan = $true; EnvFile = '.env.production' } } | Should -Not -Throw
        $text = $script:calls.Output -join "`n"
        $text | Should -BeLike '*Proyecto:   mi-proyecto*'
        $text | Should -BeLike '*Sitio:      mi-sitio*'
        $text | Should -BeLike "*Local:      1.4.2  (commit $($p.Sha))*"
        $text | Should -BeLike '*Publicada:  sin versión conocida*'
        $text | Should -BeLike '*Hay cambios por publicar*'
        $script:calls.Flutter.Count | Should -Be 0
        $script:calls.Firebase.Count | Should -Be 0
    }

    It 'con la misma versión, commit y defines publicados dice "sin cambios"' {
        $p = New-FhProject
        $script:site.Message = Get-FhMarker $p.Sha
        $script:site.VersionId = 'v-anterior'
        Set-FhMocks
        Invoke-Fh $p.Dir @{ Plan = $true; EnvFile = '.env.production' }
        ($script:calls.Output -join "`n") | Should -BeLike '*Sin cambios*'
        ($script:calls.Output -join "`n") | Should -BeLike "*Publicada:  1.4.2  (commit $($p.Sha))*"
    }

    It 'publicado fuera del cmdlet: muestra la versión de version.json y propone publicar' {
        $p = New-FhProject
        $script:site.Message = 'publicado a mano'
        $script:site.VersionId = 'v-anterior'
        $script:site.VersionJson = '1.4.2'
        Set-FhMocks
        Invoke-Fh $p.Dir @{ Plan = $true; EnvFile = '.env.production' }
        $text = $script:calls.Output -join "`n"
        $text | Should -BeLike '*Publicada:  1.4.2  (commit desconocido*'
        $text | Should -BeLike '*Hay cambios por publicar*'
    }

    It 'no imprime valores del env file (salvo proyecto y target) ni tokens' {
        $p = New-FhProject
        Set-FhMocks
        Invoke-Fh $p.Dir @{ Plan = $true; EnvFile = '.env.production' }
        $text = $script:calls.Output -join "`n"
        $text | Should -Not -BeLike "*$($script:secretValue)*"
        $text | Should -Not -BeLike "*$($script:account)*"
        $text | Should -Not -BeLike "*$($script:token)*"
        $text | Should -BeLike '*Defines:    API_URL*'
    }

    It 'falla nombrando la clave que falta, antes de consultar nada' {
        $p = New-FhProject -EnvContent "FIREBASE_HOSTING_TARGET=web`nAPI_URL=x"
        Set-FhMocks
        { Invoke-Fh $p.Dir @{ Plan = $true; EnvFile = '.env.production' } } | Should -Throw '*no define GCP_PROJECT*'
        Should -Invoke -ModuleName macss-devops Invoke-FirebaseGcloud -Times 0
    }

    It 'falla nombrando el env file que no existe' {
        $p = New-FhProject
        Set-FhMocks
        { Invoke-Fh $p.Dir @{ Plan = $true; EnvFile = '.env.uat' } } | Should -Throw "*No se encontró '.env.uat'*"
    }

    It 'falla nombrando la herramienta que falta, antes de consultar nada' {
        $p = New-FhProject
        Set-FhMocks
        Mock -ModuleName macss-devops Find-MacssTool { $Name -ne 'gcloud' }
        { Invoke-Fh $p.Dir @{ Plan = $true; EnvFile = '.env.production' } } | Should -Throw '*Falta en el PATH: gcloud*'
        Should -Invoke -ModuleName macss-devops Invoke-FirebaseGcloud -Times 0
    }
}

Describe 'Publish-FirebaseHosting -Apply' {

    BeforeEach { Reset-FhState }
    AfterEach { $env:FIREBASE_TOKEN = $null }

    It 'compila en release con los defines del env file y publica solo el target' {
        $p = New-FhProject
        $script:site.Message = Get-FhMarker $p.Sha '1.4.1'
        $script:site.VersionId = 'v-anterior'
        $script:site.VersionJson = '1.4.1'
        Set-FhMocks
        Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true }

        $script:calls.Flutter.Count | Should -Be 1
        $script:calls.Flutter[0][0..2] | Should -Be @('build', 'web', '--release')
        $script:calls.Defines.Keys | Should -Be @('API_URL')
        $script:calls.Defines['API_URL'] | Should -Be $script:secretValue

        $script:calls.Firebase.Count | Should -Be 1
        $script:calls.Firebase[0] | Should -Be @('deploy', '--only', 'hosting:web', '--project', 'mi-proyecto', '--message', (Get-FhMarker $p.Sha), '--non-interactive')
        ($script:calls.Output -join "`n") | Should -BeLike '*Publicado y verificado: 1.4.2*'
    }

    It 'la CLI de Firebase suplanta DEPLOY_SERVICE_ACCOUNT sobre las ADC, sin FIREBASE_TOKEN ni sesión guardada' {
        $p = New-FhProject
        Set-FhMocks
        Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true }
        $e = $script:calls.FirebaseEnv
        $e.Json.type | Should -Be 'impersonated_service_account'
        $e.Json.service_account_impersonation_url | Should -BeLike "*serviceAccounts/$($script:account):generateAccessToken"
        $e.Json.source_credentials.type | Should -Be 'external_account'
        $e.Token | Should -BeNullOrEmpty
        $e.Xdg | Should -Not -BeNullOrEmpty
        # Las credenciales temporales se borran y el entorno vuelve a como estaba.
        Test-Path -LiteralPath $e.Adc | Should -BeFalse
        $env:FIREBASE_TOKEN | Should -Be 'token-heredado'
    }

    It 'sin DEPLOY_SERVICE_ACCOUNT la CLI usa las ADC tal cual' {
        $p = New-FhProject -EnvContent "GCP_PROJECT=mi-proyecto`nFIREBASE_HOSTING_TARGET=web`nAPI_URL=$($script:secretValue)"
        Set-FhMocks
        Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true }
        $script:calls.FirebaseEnv.Json.type | Should -Be 'external_account'
        Should -Invoke -ModuleName macss-devops Invoke-FirebaseGcloud -ParameterFilter { ($Arguments -join ' ') -eq 'auth print-access-token' }
    }

    It 'si la versión ya está publicada, no compila ni publica y termina con éxito' {
        $p = New-FhProject
        $script:site.Message = Get-FhMarker $p.Sha
        $script:site.VersionId = 'v-anterior'
        Set-FhMocks
        { Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true } } | Should -Not -Throw
        $script:calls.Flutter.Count | Should -Be 0
        $script:calls.Firebase.Count | Should -Be 0
        ($script:calls.Output -join "`n") | Should -BeLike '*Sin cambios*'
    }

    It 'con cambios sin commit falla antes de compilar' {
        $p = New-FhProject
        Add-Content -LiteralPath (Join-Path $p.Dir 'pubspec.yaml') -Value '# cambio'
        Set-FhMocks
        { Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true } } | Should -Throw '*cambios sin commit*-AllowDirty*'
        $script:calls.Flutter.Count | Should -Be 0
    }

    It 'con -AllowDirty publica y la marca delata el contenido sin commit' {
        $p = New-FhProject
        Add-Content -LiteralPath (Join-Path $p.Dir 'pubspec.yaml') -Value '# cambio'
        Set-FhMocks
        Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true; AllowDirty = $true }
        $msg = $script:calls.Firebase[0][[array]::IndexOf($script:calls.Firebase[0], '--message') + 1]
        $msg | Should -Match "commit=$($p.Sha)-dirty-[0-9a-f]{8} "
    }

    It 'sin terminal interactiva y sin -AutoApprove falla con un mensaje claro, sin compilar' {
        $p = New-FhProject
        Set-FhMocks -Interactive $false
        { Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production' } } | Should -Throw '*-AutoApprove*'
        $script:calls.Flutter.Count | Should -Be 0
        $script:calls.Firebase.Count | Should -Be 0
    }

    It 'un fallo de compilación no publica nada' {
        $p = New-FhProject
        Set-FhMocks -FlutterExit 1
        { Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true } } | Should -Throw '*flutter build web falló*No se publicó nada*'
        $script:calls.Firebase.Count | Should -Be 0
    }

    It 'sin Application Default Credentials falla antes de compilar' {
        $p = New-FhProject
        Set-FhMocks
        Mock -ModuleName macss-devops Resolve-FirebaseAdcSource { throw "gcloud auth application-default login" }
        { Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true } } | Should -Throw '*application-default login*'
        $script:calls.Flutter.Count | Should -Be 0
    }

    It 'si firebase deploy falla, termina con error y dice cómo volver atrás' {
        $p = New-FhProject
        $script:site.Message = Get-FhMarker $p.Sha '1.4.1'
        $script:site.VersionId = 'v-anterior'
        Set-FhMocks -FirebaseExit 2
        { Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true } } |
            Should -Throw '*firebase deploy falló*hosting:clone mi-sitio@v-anterior mi-sitio:live --project mi-proyecto*'
    }

    It 'si la verificación falla, termina con error y dice cómo volver a la versión anterior' {
        $p = New-FhProject
        $script:site.Message = Get-FhMarker $p.Sha '1.4.1'
        $script:site.VersionId = 'v-anterior'
        $script:site.VersionJson = '1.4.1'
        $script:site.FollowDeploy = $false
        Set-FhMocks
        { Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true } } |
            Should -Throw "*no verificó*hosting:clone mi-sitio@v-anterior mi-sitio:live --project mi-proyecto*"
    }

    It 'si el sitio no responde 200, la verificación falla' {
        $p = New-FhProject
        $script:site.Root = 500
        Set-FhMocks
        { Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true } } | Should -Throw '*/: HTTP 500*'
    }

    It 'el contrato del .env.example se comprueba antes de compilar' {
        $p = New-FhProject
        Set-Content -LiteralPath (Join-Path $p.Dir '.env.example') -Value "API_URL=`nOTRA_CLAVE="
        & git -C $p.Dir -c user.email=prueba@example.test -c user.name=prueba add -A 2>$null
        & git -C $p.Dir -c user.email=prueba@example.test -c user.name=prueba commit -q -m contrato 2>$null
        Set-FhMocks
        { Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true } } | Should -Throw '*OTRA_CLAVE*'
        $script:calls.Flutter.Count | Should -Be 0
    }

    It 'no imprime valores del env file ni tokens en todo el -Apply' {
        $p = New-FhProject
        Set-FhMocks
        Invoke-Fh $p.Dir @{ Apply = $true; EnvFile = '.env.production'; AutoApprove = $true }
        $text = $script:calls.Output -join "`n"
        $text | Should -Not -BeLike "*$($script:secretValue)*"
        $text | Should -Not -BeLike "*$($script:account)*"
        $text | Should -Not -BeLike "*$($script:token)*"
    }
}
