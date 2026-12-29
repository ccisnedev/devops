# CloudRunHelpers.Tests.ps1
# ADR 0020: lógica pura de Publish-CloudRun. Sin gcloud, sin Docker, sin red.
# Cubre la lectura de cloudrun.yaml, la versión, el destino, la plantilla del servicio,
# el nombre de la revisión y el bloque de tráfico.

BeforeAll {
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
    Import-Module powershell-yaml -ErrorAction Stop

    function New-CloudRunFixture {
        param([string]$Yaml, [string[]]$Files = @('deploy/service.yaml', 'Dockerfile', 'pubspec.yaml'))
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("cr-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir | Out-Null
        foreach ($f in $Files) {
            $full = Join-Path $dir $f
            New-Item -ItemType Directory -Path (Split-Path $full) -Force | Out-Null
            Set-Content -LiteralPath $full -Value 'version: 1.0.0'
        }
        Set-Content -LiteralPath (Join-Path $dir 'cloudrun.yaml') -Value $Yaml
        return $dir
    }

    function Read-CloudRunConfigIn {
        param([string]$Dir)
        Push-Location $Dir
        try { InModuleScope macss-devops { Read-CloudRunConfig } }
        finally { Pop-Location }
    }

    function Invoke-InModule {
        param([scriptblock]$Script, [hashtable]$Parameters = @{})
        InModuleScope macss-devops -Parameters (@{ Body = $Script } + $Parameters) { param($Body) & $Body }
    }

    $script:validYaml = @"
service: demo-api
template: deploy/service.yaml
version_file: pubspec.yaml
"@
}

AfterAll {
    Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'cr-test-*' -Directory -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Read-CloudRunConfig' {

    It 'lee una configuración válida y aplica dockerfile y context por omisión' {
        $config = Read-CloudRunConfigIn (New-CloudRunFixture -Yaml $script:validYaml)
        $config.service | Should -Be 'demo-api'
        $config.template | Should -Be 'deploy/service.yaml'
        $config.dockerfile | Should -Be 'Dockerfile'
        $config.context | Should -Be '.'
    }

    It 'conserva dockerfile, context y verify declarados' {
        $yaml = $script:validYaml + "`ndockerfile: Dockerfile`ncontext: .`nverify:`n  - path: /health`n    version: true`n"
        $config = Read-CloudRunConfigIn (New-CloudRunFixture -Yaml $yaml)
        @($config.verify).Count | Should -Be 1
        $config.verify[0].path | Should -Be '/health'
        $config.verify[0].version | Should -BeTrue
    }

    It 'falla si no existe cloudrun.yaml' {
        $dir = Join-Path ([IO.Path]::GetTempPath()) ("cr-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir | Out-Null
        { Read-CloudRunConfigIn $dir } | Should -Throw '*No se encontró*cloudrun.yaml*'
    }

    It "falla nombrando la clave obligatoria '<Key>' cuando falta" -ForEach @(
        @{ Key = 'service'; Yaml = "template: deploy/service.yaml`nversion_file: pubspec.yaml`n" }
        @{ Key = 'template'; Yaml = "service: demo-api`nversion_file: pubspec.yaml`n" }
        @{ Key = 'version_file'; Yaml = "service: demo-api`ntemplate: deploy/service.yaml`n" }
    ) {
        { Read-CloudRunConfigIn (New-CloudRunFixture -Yaml $Yaml) } | Should -Throw "*no declara '$Key'*"
    }

    It "falla si el archivo '<Missing>' no existe" -ForEach @(
        @{ Missing = 'deploy/service.yaml'; Files = @('Dockerfile', 'pubspec.yaml') }
        @{ Missing = 'Dockerfile'; Files = @('deploy/service.yaml', 'pubspec.yaml') }
        @{ Missing = 'pubspec.yaml'; Files = @('deploy/service.yaml', 'Dockerfile') }
    ) {
        $dir = New-CloudRunFixture -Yaml $script:validYaml -Files $Files
        { Read-CloudRunConfigIn $dir } | Should -Throw "*$Missing*no existe*"
    }
}

Describe 'Get-CloudRunVersion' {

    BeforeAll {
        function Get-VersionOf {
            param([string]$FileName, [string]$Content, [string]$Pattern)
            $dir = Join-Path ([IO.Path]::GetTempPath()) ("cr-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
            New-Item -ItemType Directory -Path $dir | Out-Null
            $path = Join-Path $dir $FileName
            Set-Content -LiteralPath $path -Value $Content
            InModuleScope macss-devops -Parameters @{ P = $path; R = $Pattern } { param($P, $R) Get-CloudRunVersion -Path $P -Pattern $R }
        }
    }

    It 'lee la versión de una constante del código con version_pattern' {
        $dart = "import 'x.dart';`nconst String _serviceVersion = '2.42.0';`nvoid main() {}"
        Get-VersionOf 'server.dart' $dart "_serviceVersion\s*=\s*'([^']+)'" | Should -Be '2.42.0'
    }

    It 'falla si version_pattern no coincide' {
        { Get-VersionOf 'server.dart' 'void main() {}' "_serviceVersion\s*=\s*'([^']+)'" } | Should -Throw '*No se pudo leer la versión*'
    }

    It 'falla si version_pattern coincide más de una vez' {
        { Get-VersionOf 'server.dart' "v = '1.0.0';`nv = '2.0.0';" "v = '([^']+)'" } | Should -Throw '*una sola vez*'
    }

    It 'falla si version_pattern no tiene grupo de captura' {
        { Get-VersionOf 'server.dart' "v = '1.0.0';" "v = '[^']+'" } | Should -Throw '*grupo de captura*'
    }

    It 'lee la versión de pubspec.yaml' {
        Get-VersionOf 'pubspec.yaml' "name: api`nversion: 1.4.2`ndescription: x" | Should -Be '1.4.2'
    }

    It 'descarta el número de compilación de pubspec.yaml' {
        Get-VersionOf 'pubspec.yaml' "version: 1.4.2+17" | Should -Be '1.4.2'
    }

    It 'acepta la versión entre comillas' {
        Get-VersionOf 'pubspec.yaml' 'version: "2.0.0"' | Should -Be '2.0.0'
    }

    It 'no confunde una dependencia con la versión del paquete' {
        Get-VersionOf 'pubspec.yaml' "name: api`nversion: 3.1.0`ndependencies:`n  http: ^1.0.0" | Should -Be '3.1.0'
    }

    It 'lee la versión de package.json' {
        Get-VersionOf 'package.json' '{ "name": "api", "version": "0.9.1" }' | Should -Be '0.9.1'
    }

    It 'falla si el archivo no declara versión' {
        { Get-VersionOf 'pubspec.yaml' 'name: api' } | Should -Throw '*No se pudo leer la versión*'
    }

    It 'falla si package.json no tiene versión' {
        { Get-VersionOf 'package.json' '{ "name": "api" }' } | Should -Throw '*No se pudo leer la versión*'
    }
}

Describe 'Resolve-CloudRunTarget' {

    BeforeAll {
        $script:fullEnv = @{
            GCP_PROJECT            = 'proyecto-ejemplo'
            GCP_REGION             = 'us-central1'
            DEPLOY_SERVICE_ACCOUNT = 'deploy@proyecto-ejemplo.iam.gserviceaccount.com'
            IMAGE_REPOSITORY       = 'us-central1-docker.pkg.dev/proyecto-ejemplo/repo'
        }
        function Resolve-Cr { param([hashtable]$E) InModuleScope macss-devops -Parameters @{ E = $E } { param($E) Resolve-CloudRunTarget -EnvVars $E -EnvFile '.env.test' } }
    }

    It 'devuelve el destino a partir del env file' {
        $t = Resolve-Cr $script:fullEnv
        $t.Project | Should -Be 'proyecto-ejemplo'
        $t.Region | Should -Be 'us-central1'
        $t.ServiceAccount | Should -Be 'deploy@proyecto-ejemplo.iam.gserviceaccount.com'
        $t.Repository | Should -Be 'us-central1-docker.pkg.dev/proyecto-ejemplo/repo'
    }

    It 'quita la barra final del repositorio de imágenes' {
        $e = $script:fullEnv.Clone(); $e['IMAGE_REPOSITORY'] += '/'
        (Resolve-Cr $e).Repository | Should -Be 'us-central1-docker.pkg.dev/proyecto-ejemplo/repo'
    }

    It "falla nombrando '<Key>' y el env file cuando falta" -ForEach @(
        @{ Key = 'GCP_PROJECT' }, @{ Key = 'GCP_REGION' }, @{ Key = 'DEPLOY_SERVICE_ACCOUNT' }, @{ Key = 'IMAGE_REPOSITORY' }
    ) {
        $e = $script:fullEnv.Clone(); $e.Remove($Key)
        { Resolve-Cr $e } | Should -Throw "*'.env.test' no define $Key*"
    }
}

Describe 'Expand-CloudRunTemplate' {

    BeforeAll {
        function Expand-Cr { param([string]$T, [hashtable]$V) InModuleScope macss-devops -Parameters @{ T = $T; V = $V } { param($T, $V) Expand-CloudRunTemplate -Template $T -Values $V } }
    }

    It 'sustituye cada ${NOMBRE} por su valor, también si se repite' {
        Expand-Cr 'a: ${X}`nb: ${Y}`nc: ${X}' @{ X = '1'; Y = 'dos' } | Should -Be 'a: 1`nb: dos`nc: 1'
    }

    It 'no expande ni exige las variables nombradas en una línea de comentario' {
        $out = Expand-Cr "# usa `${NO_DEFINIDA}`nimagen: `${X}`n  # y `${OTRA}" @{ X = 'v1' }
        $out | Should -Be "# usa `${NO_DEFINIDA}`nimagen: v1`n  # y `${OTRA}"
    }

    It 'deja intacto un texto sin variables' {
        Expand-Cr 'solo: texto' @{} | Should -Be 'solo: texto'
    }

    It 'no toca marcas que no son ${NOMBRE} (por ejemplo $NOMBRE o ${1x})' {
        Expand-Cr 'a: $X b: ${1x}' @{ X = 'v' } | Should -Be 'a: $X b: ${1x}'
    }

    It 'convierte valores no textuales' {
        Expand-Cr 'n: ${N}' @{ N = 42 } | Should -Be 'n: 42'
    }

    It 'falla nombrando la variable que no está definida' {
        { Expand-Cr 'a: ${DEFINIDA} b: ${FALTA}' @{ DEFINIDA = 'x' } } | Should -Throw '*FALTA*'
    }

    It 'nombra todas las variables faltantes, sin repetir y en orden' {
        { Expand-Cr '${ZETA} ${ALFA} ${ZETA}' @{} } | Should -Throw '*ALFA, ZETA*'
    }

    It 'trata un valor vacío como no definido' {
        { Expand-Cr 'a: ${VACIA}' @{ VACIA = '' } } | Should -Throw '*VACIA*'
    }
}

Describe 'Get-CloudRunRevisionName' {

    BeforeAll {
        function Get-RevName {
            param([string]$Service = 'demo-api', [string]$Version = '1.2.3', [string]$Sha = 'abc1234', [string]$Yaml = 'a: 1')
            InModuleScope macss-devops -Parameters @{ S = $Service; V = $Version; H = $Sha; Y = $Yaml } {
                param($S, $V, $H, $Y) Get-CloudRunRevisionName -Service $S -Version $V -ShortSha $H -ConfigYaml $Y
            }
        }
    }

    It 'es determinista: los mismos datos dan el mismo nombre' {
        Get-RevName | Should -Be (Get-RevName)
    }

    It 'incluye servicio, versión, commit y una huella de seis caracteres' {
        Get-RevName | Should -Match '^demo-api-v1-2-3-abc1234-[0-9a-f]{6}$'
    }

    It 'cambia cuando cambia la configuración' {
        Get-RevName -Yaml 'a: 1' | Should -Not -Be (Get-RevName -Yaml 'a: 2')
    }

    It 'cambia cuando cambia la versión' {
        Get-RevName -Version '1.2.3' | Should -Not -Be (Get-RevName -Version '1.2.4')
    }

    It 'cambia cuando cambia el commit' {
        Get-RevName -Sha 'abc1234' | Should -Not -Be (Get-RevName -Sha 'def5678')
    }

    It 'no depende de los saltos de línea de la plataforma' {
        Get-RevName -Yaml "a: 1`r`nb: 2" | Should -Be (Get-RevName -Yaml "a: 1`nb: 2")
    }

    It 'cumple las reglas de nombre de Cloud Run' {
        $name = Get-RevName -Service 'Demo_API' -Version '1.2.3-rc.1' -Sha 'ABC1234-dirty'
        $name | Should -Match '^[a-z][a-z0-9-]*[a-z0-9]$'
        $name.Length | Should -BeLessOrEqual 63
    }

    It 'convierte mayúsculas y caracteres no válidos en minúsculas y guiones' {
        Get-RevName -Service 'Demo_API' -Version '1.0' | Should -Match '^demo-api-v1-0-'
    }

    It 'marca con -dirty el commit de un árbol con cambios' {
        Get-RevName -Sha 'abc1234-dirty' | Should -Match '^demo-api-v1-2-3-abc1234-dirty-[0-9a-f]{6}$'
    }

    It 'falla si el nombre supera los 63 caracteres' {
        { Get-RevName -Service ('s' * 50) } | Should -Throw '*63*'
    }
}

Describe 'Get-CloudRunTraffic' {

    BeforeAll {
        function Get-Tr { param($Service) InModuleScope macss-devops -Parameters @{ S = $Service } { param($S) Get-CloudRunTraffic -Service $S } }
    }

    It 'devuelve una lista vacía si el servicio no existe' {
        @(Get-Tr $null).Count | Should -Be 0
    }

    It 'el porcentaje es 0 si falta percent, es nulo o vale 0, y si no es su valor' -ForEach @(
        @{ Entry = @{ revisionName = 'r' }; Expected = 0 }
        @{ Entry = @{ revisionName = 'r'; percent = $null }; Expected = 0 }
        @{ Entry = @{ revisionName = 'r'; percent = 0 }; Expected = 0 }
        @{ Entry = @{ revisionName = 'r'; percent = 37 }; Expected = 37 }
    ) {
        $percent = @(Get-Tr @{ status = @{ traffic = @($Entry) } })[0].Percent
        $percent | Should -BeOfType [int]
        $percent | Should -Be $Expected
    }

    It 'traduce el reparto vivo a revisión, porcentaje, etiqueta y URL' {
        $service = @{ status = @{ traffic = @(
                    @{ revisionName = 'api-v1-aaa'; percent = 100 }
                    @{ revisionName = 'api-v2-bbb'; tag = 'candidata'; url = 'https://candidata---api-x.a.run.app' }
                ) } }
        $t = @(Get-Tr $service)
        $t.Count | Should -Be 2
        $t[0].Revision | Should -Be 'api-v1-aaa'
        $t[0].Percent | Should -Be 100
        $t[0].Tag | Should -BeNullOrEmpty
        $t[1].Revision | Should -Be 'api-v2-bbb'
        $t[1].Percent | Should -Be 0
        $t[1].Tag | Should -Be 'candidata'
        $t[1].Url | Should -Be 'https://candidata---api-x.a.run.app'
    }

    It 'devuelve el porcentaje como entero' {
        $t = @(Get-Tr @{ status = @{ traffic = @(@{ revisionName = 'r'; percent = 30 }) } })
        $t[0].Percent | Should -BeOfType [int]
    }
}

Describe 'ConvertTo-CloudRunTrafficYaml' {

    BeforeAll {
        function ConvertTo-TrYaml {
            param([hashtable[]]$Live = @(), [string]$Candidate = 'api-v2-bbb')
            InModuleScope macss-devops -Parameters @{ L = $Live; C = $Candidate } { param($L, $C) ConvertTo-CloudRunTrafficYaml -Live $L -Candidate $C }
        }
        function Parse-Traffic { param([string]$Yaml) @((ConvertFrom-Yaml ($Yaml -replace '(?m)^  ', '')).traffic) }
    }

    It 'en el primer despliegue la revisión nueva recibe el 100 % y la etiqueta candidata' {
        $t = @(Parse-Traffic (ConvertTo-TrYaml -Live @()))
        $t.Count | Should -Be 1
        $t[0].revisionName | Should -Be 'api-v2-bbb'
        $t[0].percent | Should -Be 100
        $t[0].tag | Should -Be 'candidata'
    }

    It 'conserva el reparto vivo y agrega la candidata con 0 %' {
        $live = @(@{ Revision = 'api-v1-aaa'; Percent = 100; Tag = $null; Url = $null })
        $t = @(Parse-Traffic (ConvertTo-TrYaml -Live $live))
        $t.Count | Should -Be 2
        $t[0].revisionName | Should -Be 'api-v1-aaa'
        $t[0].percent | Should -Be 100
        $t[1].revisionName | Should -Be 'api-v2-bbb'
        $t[1].percent | Should -Be 0
        $t[1].tag | Should -Be 'candidata'
    }

    It 'el bloque cuelga de spec: con la sangría de la plantilla' {
        $yaml = ConvertTo-TrYaml -Live @(@{ Revision = 'a'; Percent = 100; Tag = $null; Url = $null })
        $yaml | Should -Match '^  traffic:'
    }

    It 'conserva la etiqueta anterior en una revisión que ya no recibe tráfico' {
        $live = @(
            @{ Revision = 'api-v1-aaa'; Percent = 0; Tag = 'anterior'; Url = $null }
            @{ Revision = 'api-v0-zzz'; Percent = 100; Tag = $null; Url = $null }
        )
        $t = @(Parse-Traffic (ConvertTo-TrYaml -Live $live))
        $prev = @($t | Where-Object { $_.tag -eq 'anterior' })
        $prev.Count | Should -Be 1
        $prev[0].revisionName | Should -Be 'api-v1-aaa'
        $prev[0].percent | Should -Be 0
    }

    It 'la suma de porcentajes del bloque es 100' {
        $live = @(
            @{ Revision = 'a'; Percent = 70; Tag = $null; Url = $null }
            @{ Revision = 'b'; Percent = 30; Tag = $null; Url = $null }
        )
        $sum = (Parse-Traffic (ConvertTo-TrYaml -Live $live) | Measure-Object -Property percent -Sum).Sum
        $sum | Should -Be 100
    }

    It 'no mueve el porcentaje que la candidata ya tenía' {
        $live = @(
            @{ Revision = 'api-v1-aaa'; Percent = 70; Tag = $null; Url = $null }
            @{ Revision = 'api-v2-bbb'; Percent = 30; Tag = 'candidata'; Url = $null }
        )
        $t = @(Parse-Traffic (ConvertTo-TrYaml -Live $live -Candidate 'api-v2-bbb'))
        (@($t | Where-Object { $_.revisionName -eq 'api-v2-bbb' })[0]).percent | Should -Be 30
        (@($t | Where-Object { $_.revisionName -eq 'api-v1-aaa' })[0]).percent | Should -Be 70
    }

    It 'falla si el reparto vivo no suma 100 %' {
        $live = @(@{ Revision = 'a'; Percent = 60; Tag = $null; Url = $null })
        { ConvertTo-TrYaml -Live $live } | Should -Throw '*no suma 100*'
    }
}

Describe 'ConvertFrom-CloudRunResponseContent' {
    BeforeAll {
        function Convert-Body { param($Content) & (Get-Module macss-devops) { param($c) ConvertFrom-CloudRunResponseContent -Content $c } $Content }
    }

    It 'decodifica un cuerpo en bytes (application/health+json)' {
        $bytes = [Text.Encoding]::UTF8.GetBytes('{"status":"pass","version":"2.42.0"}')
        ((Convert-Body $bytes) | ConvertFrom-Json).version | Should -Be '2.42.0'
    }

    It 'deja igual un cuerpo que ya es texto' {
        Convert-Body '{"version":"1.0.0"}' | Should -Be '{"version":"1.0.0"}'
    }

    It 'devuelve cadena vacía si no hay cuerpo' {
        Convert-Body $null | Should -Be ''
    }
}

Describe 'Publish-CloudRun con cambios sin commit (#122)' {

    BeforeAll {
        $script:repo = Join-Path ([IO.Path]::GetTempPath()) ("cr-dirty-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:repo | Out-Null
        Push-Location $script:repo
        git init -q . 2>$null
        git config user.email prueba@ejemplo.test; git config user.name prueba; git config core.autocrlf false
        Set-Content index.js 'v1'
        git add -A; git commit -q -m inicial
        Pop-Location
        function Get-Dirty { InModuleScope macss-devops -Parameters @{ P = $script:repo } { param($P) Get-CloudRunDirtyFingerprint -Path $P } }
        function Get-Name { param([string]$Dirty) InModuleScope macss-devops -Parameters @{ D = $Dirty } { param($D) Get-CloudRunRevisionName -Service svc -Version 1.0.0 -ShortSha abc1234-dirty -ConfigYaml 'a: 1' -DirtyFingerprint $D } }
    }
    AfterAll { Remove-Item -LiteralPath $script:repo -Recurse -Force -ErrorAction SilentlyContinue }

    It 'cada contenido sin commit da una revisión distinta, y el mismo contenido la misma' {
        Set-Content (Join-Path $script:repo 'index.js') 'v2'
        $v2 = Get-Dirty
        Get-Dirty | Should -Be $v2
        Set-Content (Join-Path $script:repo 'index.js') 'v3'
        $v3 = Get-Dirty
        $v3 | Should -Not -Be $v2
        Get-Name $v3 | Should -Not -Be (Get-Name $v2)
        Get-Name $v2 | Should -Be (Get-Name $v2)
    }

    It 'un archivo sin seguimiento también cambia la huella, y su contenido cuenta' {
        $before = Get-Dirty
        Set-Content (Join-Path $script:repo 'nuevo.js') 'a'
        $withA = Get-Dirty
        $withA | Should -Not -Be $before
        Set-Content (Join-Path $script:repo 'nuevo.js') 'b'
        Get-Dirty | Should -Not -Be $withA
    }

    It 'sin huella el nombre es el de siempre' {
        $plain = InModuleScope macss-devops { Get-CloudRunRevisionName -Service svc -Version 1.0.0 -ShortSha abc1234 -ConfigYaml 'a: 1' }
        InModuleScope macss-devops { Get-CloudRunRevisionName -Service svc -Version 1.0.0 -ShortSha abc1234 -ConfigYaml 'a: 1' -DirtyFingerprint '' } | Should -Be $plain
    }
}

Describe 'ConvertTo-CloudRunTrafficYaml conserva las etiquetas ajenas (#124)' {

    BeforeAll {
        function ConvertTo-TrYaml2 {
            param([hashtable[]]$Live = @(), [string]$Candidate = 'svc-r2')
            InModuleScope macss-devops -Parameters @{ L = $Live; C = $Candidate } { param($L, $C) ConvertTo-CloudRunTrafficYaml -Live $L -Candidate $C }
        }
        function Parse-Traffic2 { param([string]$Yaml) @((ConvertFrom-Yaml ($Yaml -replace '(?m)^  ', '')).traffic) }
    }

    It 'conserva una etiqueta ajena en la revisión que atiende' {
        $t = @(Parse-Traffic2 (ConvertTo-TrYaml2 -Live @(@{ Revision = 'svc-r1'; Percent = 100; Tag = 'beta' })))
        ($t | Where-Object { $_.tag -eq 'beta' }).revisionName | Should -Be 'svc-r1'
        ($t | Where-Object { $_.tag -eq 'beta' }).percent | Should -Be 0
        ($t | ForEach-Object { [int]$_.percent } | Measure-Object -Sum).Sum | Should -Be 100
        ($t | Where-Object { $_.tag -eq 'candidata' }).revisionName | Should -Be 'svc-r2'
    }

    It 'conserva una etiqueta ajena en una revisión sin tráfico' {
        $live = @(@{ Revision = 'svc-r1'; Percent = 100; Tag = $null }, @{ Revision = 'svc-r0'; Percent = 0; Tag = 'qa' })
        $t = @(Parse-Traffic2 (ConvertTo-TrYaml2 -Live $live))
        ($t | Where-Object { $_.tag -eq 'qa' }).revisionName | Should -Be 'svc-r0'
    }

    It 'no duplica las etiquetas propias' {
        $live = @(@{ Revision = 'svc-r1'; Percent = 100; Tag = $null }, @{ Revision = 'svc-r0'; Percent = 0; Tag = 'anterior' }, @{ Revision = 'svc-rx'; Percent = 0; Tag = 'candidata' })
        $t = @(Parse-Traffic2 (ConvertTo-TrYaml2 -Live $live))
        @($t | Where-Object { $_.tag -eq 'anterior' }).Count | Should -Be 1
        @($t | Where-Object { $_.tag -eq 'candidata' }).Count | Should -Be 1
        ($t | Where-Object { $_.tag -eq 'candidata' }).revisionName | Should -Be 'svc-r2'
    }
}
