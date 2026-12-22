# StaticWebHelpers.Tests.ps1
# Publish-StaticWeb (ADR 0023): configuración, variables del build, manifiesto, empaquetado,
# identidad del release y plan. Todo sin servidor: el sondeo y la instalación reales se prueban en
# PublishStaticWeb.e2e.container.test.sh.

BeforeAll {
    Import-Module powershell-yaml -ErrorAction Stop
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"
    . "$PSScriptRoot/../Private/DeployPlan.ps1"
    . "$PSScriptRoot/../Private/FlutterWebPlan.ps1"
    . "$PSScriptRoot/../Private/StaticWebHelpers.ps1"

    function New-Project {
        param([string]$PackageJson = '{"name":"@org/web","version":"2.4.30"}', [string]$Pubspec)
        $dir = Join-Path ([IO.Path]::GetTempPath()) "staticweb-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        if ($PackageJson) { Set-Content -Path (Join-Path $dir 'package.json') -Value $PackageJson }
        if ($Pubspec) { Set-Content -Path (Join-Path $dir 'pubspec.yaml') -Value $Pubspec }
        return $dir
    }

    function New-Config {
        param([hashtable]$Overrides = @{})
        $c = @{ port = 4100; build = @{ command = 'npm run build'; output = 'out' } }
        foreach ($k in $Overrides.Keys) { $c[$k] = $Overrides[$k] }
        return $c
    }
}

Describe "Resolve-StaticWebConfig — nombre y versión" {
    BeforeEach { $script:dir = New-Project }
    AfterEach { Remove-Item -Recurse -Force $script:dir -ErrorAction SilentlyContinue }

    It "toma version de package.json y quita el scope del nombre" {
        $c = Resolve-StaticWebConfig -ProjectRoot $script:dir -PublishConfig (New-Config)
        $c.Name | Should -Be 'web'
        $c.Version | Should -Be '2.4.30'
        $c.VersionSource | Should -Be 'package.json'
    }

    It "publish.yaml puede fijar el nombre de despliegue (issue #100)" {
        (Resolve-StaticWebConfig -ProjectRoot $script:dir -PublishConfig (New-Config @{ name = 'panel' })).Name | Should -Be 'panel'
    }

    It "rechaza un nombre que no sirve como directorio ni site de nginx" {
        { Resolve-StaticWebConfig -ProjectRoot $script:dir -PublishConfig (New-Config @{ name = 'Mi Sitio' }) } |
            Should -Throw "*name:*minúsculas*"
    }

    It "usa pubspec.yaml cuando no hay package.json, sin el build number" {
        $p = New-Project -PackageJson '' -Pubspec "name: tienda`nversion: 1.2.3+45"
        try {
            $c = Resolve-StaticWebConfig -ProjectRoot $p -PublishConfig (New-Config)
            $c.Name | Should -Be 'tienda'
            $c.Version | Should -Be '1.2.3'
            $c.VersionSource | Should -Be 'pubspec.yaml'
        } finally { Remove-Item -Recurse -Force $p }
    }

    It "falla si no hay de dónde sacar la versión" {
        $p = New-Project -PackageJson ''
        try { { Resolve-StaticWebConfig -ProjectRoot $p -PublishConfig (New-Config) } | Should -Throw "*package.json ni pubspec.yaml*" }
        finally { Remove-Item -Recurse -Force $p }
    }

    It "falla si package.json no declara version" {
        $p = New-Project -PackageJson '{"name":"web"}'
        try { { Resolve-StaticWebConfig -ProjectRoot $p -PublishConfig (New-Config) } | Should -Throw "*no declara 'version'*" }
        finally { Remove-Item -Recurse -Force $p }
    }
}

Describe "Resolve-StaticWebConfig — puerto, build y rutas" {
    BeforeAll { $script:dir = New-Project }
    AfterAll { Remove-Item -Recurse -Force $script:dir -ErrorAction SilentlyContinue }

    It "rechaza el placeholder del template como puerto" {
        { Resolve-StaticWebConfig -ProjectRoot $script:dir -PublishConfig (New-Config @{ port = '<PORT>' }) } | Should -Throw "*no es un puerto válido*"
    }

    It "exige build.command" {
        { Resolve-StaticWebConfig -ProjectRoot $script:dir -PublishConfig (New-Config @{ build = @{ output = 'out' } }) } | Should -Throw "*build.command*"
    }

    It "exige build.output" {
        { Resolve-StaticWebConfig -ProjectRoot $script:dir -PublishConfig (New-Config @{ build = @{ command = 'x' } }) } | Should -Throw "*build.output*"
    }

    It "rechaza una salida fuera del proyecto o igual a la raíz" -TestCases @(
        @{ Out = '../dist' }, @{ Out = '.' }, @{ Out = 'a/../../b' }, @{ Out = '/var/www' }
    ) {
        param($Out)
        { Resolve-StaticWebConfig -ProjectRoot $script:dir -PublishConfig (New-Config @{ build = @{ command = 'x'; output = $Out } }) } |
            Should -Throw "*dentro del proyecto*"
    }

    It "normaliza la salida con '/' y sin barra final" {
        (Resolve-StaticWebConfig -ProjectRoot $script:dir -PublishConfig (New-Config @{ build = @{ command = 'x'; output = 'build\web\' } })).BuildOutput |
            Should -Be 'build/web'
    }

    It "routing es 'spa' por omisión" {
        (Resolve-StaticWebConfig -ProjectRoot $script:dir -PublishConfig (New-Config)).Routing | Should -Be 'spa'
    }

    It "acepta routing 'files'" {
        (Resolve-StaticWebConfig -ProjectRoot $script:dir -PublishConfig (New-Config @{ routing = 'files' })).Routing | Should -Be 'files'
    }

    It "rechaza un routing desconocido" {
        { Resolve-StaticWebConfig -ProjectRoot $script:dir -PublishConfig (New-Config @{ routing = 'pages' }) } | Should -Throw "*'spa'*'files'*"
    }
}

Describe "Get-StaticWebBuildEnv" {
    It "pasa al build las claves de la app y deja fuera las MACSS_*" {
        $f = New-TemporaryFile
        try {
            Set-Content $f @('MACSS_DEPLOY_SSH_ALIAS=uat', 'NEXT_PUBLIC_API_URL=https://api.example.test', '# comentario', 'NEXT_PUBLIC_SITE_URL="https://example.test"')
            $e = Get-StaticWebBuildEnv -Path $f
            @($e.Vars.Keys) | Should -Be @('NEXT_PUBLIC_API_URL', 'NEXT_PUBLIC_SITE_URL')
            $e.Vars['NEXT_PUBLIC_SITE_URL'] | Should -Be 'https://example.test'
            $e.SecretLikeKeys.Count | Should -Be 0
        } finally { Remove-Item $f }
    }

    It "marca los nombres que parecen secretos" {
        $f = New-TemporaryFile
        try {
            Set-Content $f "VITE_API_KEY=x`nAUTH_TOKEN=y`nVITE_URL=z"
            (Get-StaticWebBuildEnv -Path $f).SecretLikeKeys | Should -Be @('AUTH_TOKEN', 'VITE_API_KEY')
        } finally { Remove-Item $f }
    }
}

Describe "Invoke-StaticWebBuild" {
    BeforeEach { $script:dir = New-Project }
    AfterEach { Remove-Item -Recurse -Force $script:dir -ErrorAction SilentlyContinue }

    It "corre el comando en el proyecto, con las variables del env file, sin dejarlas en la sesión" {
        $be = [pscustomobject]@{ Vars = [ordered]@{ MACSS_TEST_BUILD_VAR = 'uat' } }
        Invoke-StaticWebBuild -ProjectRoot $script:dir -BuildEnv $be `
            -Command 'Set-Content -Path ./visto.txt -Value $env:MACSS_TEST_BUILD_VAR'
        (Get-Content (Join-Path $script:dir 'visto.txt')) | Should -Be 'uat'
        $env:MACSS_TEST_BUILD_VAR | Should -BeNullOrEmpty
    }

    It "falla si el build falla" {
        { Invoke-StaticWebBuild -ProjectRoot $script:dir -Command 'exit 3' } | Should -Throw "*código 3*"
    }
}

Describe "New-StaticWebManifest y New-StaticWebArchive" {
    BeforeEach {
        $script:dir = New-Project
        $script:out = Join-Path $script:dir 'out'
        New-Item -ItemType Directory -Path (Join-Path $script:out 'casos') -Force | Out-Null
        Set-Content (Join-Path $script:out 'index.html') '<html></html>'
        Set-Content (Join-Path $script:out 'casos/detalle.html') '<html></html>'
    }
    AfterEach { Remove-Item -Recurse -Force $script:dir -ErrorAction SilentlyContinue }

    It "el manifiesto declara nombre, versión y release completo" {
        $p = New-StaticWebManifest -OutputPath $script:out -Name 'web' -Version '2.4.30' -ReleaseId 'v2.4.30+abc1234'
        Split-Path -Leaf $p | Should -Be 'macss-release.json'
        $m = Get-Content $p -Raw | ConvertFrom-Json
        $m.release | Should -Be 'v2.4.30+abc1234'
        $m.version | Should -Be '2.4.30'
    }

    It "el tar.gz lleva los archivos en la raíz y las rutas con '/'" {
        $tgz = Join-Path $script:dir 'site.tar.gz'
        New-StaticWebArchive -OutputPath $script:out -Destination $tgz
        $entries = @(& tar -tzf $tgz) | ForEach-Object { $_ -replace '^\./', '' } | Where-Object { $_ }
        $entries | Should -Contain 'index.html'
        $entries | Should -Contain 'casos/detalle.html'
        ($entries -join "`n") | Should -Not -Match '\\'
    }
}

Describe "Resolve-ReleaseIdentity" {
    BeforeAll {
        $script:repo = Join-Path ([IO.Path]::GetTempPath()) "relid-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        New-Item -ItemType Directory -Path $script:repo | Out-Null
        git -C $script:repo init -q
        git -C $script:repo -c user.email=t@example.test -c user.name=t commit -q --allow-empty -m init
        $script:sha = (git -C $script:repo rev-parse --short HEAD).Trim()
    }
    AfterAll { Remove-Item -Recurse -Force $script:repo -ErrorAction SilentlyContinue }

    It "árbol limpio: v{versión}+{commit}" {
        (Resolve-ReleaseIdentity -ProjectRoot $script:repo -Version '2.4.30').ReleaseId | Should -Be "v2.4.30+$script:sha"
    }

    It "árbol sucio: falla nombrando el artefacto y -AllowDirty" {
        Set-Content (Join-Path $script:repo 'nuevo.txt') 'x'
        try {
            { Resolve-ReleaseIdentity -ProjectRoot $script:repo -Version '1.0.0' -Artifact 'El sitio' } | Should -Throw "El árbol*El sitio se arma*-AllowDirty*"
            (Resolve-ReleaseIdentity -ProjectRoot $script:repo -Version '1.0.0' -AllowDirty 3>$null).ReleaseId | Should -Be "v1.0.0+$script:sha-dirty"
            (Resolve-ReleaseIdentity -ProjectRoot $script:repo -Version '1.0.0' -Lenient).Dirty | Should -BeTrue
        } finally { Remove-Item (Join-Path $script:repo 'nuevo.txt') }
    }
}

Describe "ConvertTo-StaticWebPlan" {
    BeforeAll {
        $script:config = [pscustomobject]@{
            Name = 'web'; Version = '2.4.30'; VersionSource = 'package.json'; Port = 4100
            BuildCommand = 'npm run build'; BuildOutput = 'out'; Routing = 'files'
        }
        $script:identity = [pscustomobject]@{ ReleaseId = 'v2.4.30+abc1234'; InGitRepo = $true; Dirty = $false }

        function New-StaticPlan {
            param([hashtable]$Probe = @{}, $Identity = $script:identity, $BuildEnv)
            $p = @{ Current = 'v2.4.29+0000000'; Release = 'new'; Nginx = 'exists'; NginxPorts = @(4100)
                    WebDir = 'writable'; Sudo = 'no'; DeployUser = 'deploy'; DeployGroup = 'deploy' }
            foreach ($k in $Probe.Keys) { $p[$k] = $Probe[$k] }
            ConvertTo-StaticWebPlan -Probe ([pscustomobject]$p) -Config $script:config -Identity $Identity `
                -Server 'uat' -IP '192.0.2.10' -RemoteWebRoot '/var/www' -BuildEnv $BuildEnv
        }
        function Get-Cell { param($Plan, $Section, $Label) ConvertTo-DeployPlanRow $Plan.Sections[$Section][$Label] }
    }

    It "identifica el cmdlet, el release y el build" {
        $plan = New-StaticPlan
        $plan.Cmdlet | Should -Be 'Publish-StaticWeb'
        $plan.Sections['Configuración local']['Release'] | Should -Be 'v2.4.30+abc1234'
        $plan.Sections['Configuración local']['Build'] | Should -Be 'npm run build → out/'
    }

    It "un site que no sirve desde current bloquea" {
        @(Get-DeployPlanBlocker -Plan (New-StaticPlan @{ Nginx = 'root-mismatch' })).Count | Should -Be 1
    }

    It "un puerto ocupado bloquea" {
        @(Get-DeployPlanBlocker -Plan (New-StaticPlan @{ Nginx = 'port-in-use'; NginxPorts = @() })).Count | Should -Be 1
    }

    It "un site nuevo se anuncia con su modo de rutas" {
        $plan = New-StaticPlan @{ Nginx = 'will-create'; NginxPorts = @(); Sudo = 'yes' }
        ($plan.Actions -join "`n") | Should -Match 'Crear configuración nginx en puerto 4100 \(rutas: files\)'
        @(Get-DeployPlanBlocker -Plan $plan).Count | Should -Be 0
    }

    It "un site nuevo sin sudo bloquea y explica la preparación única" {
        $plan = New-StaticPlan @{ Nginx = 'will-create'; NginxPorts = @(); Sudo = 'no' }
        $cell = Get-Cell $plan 'Estado del servidor' 'Nginx'
        $cell.Level | Should -Be 'error'
        $cell.Text | Should -Match 'requiere sudo.*root /var/www/web/current'
    }

    It "un site existente no necesita sudo" {
        @(Get-DeployPlanBlocker -Plan (New-StaticPlan @{ Sudo = 'no' })).Count | Should -Be 0
    }

    It "la carpeta escribible por el usuario de despliegue es 'ok'" {
        (Get-Cell (New-StaticPlan) 'Estado del servidor' 'Carpeta').Level | Should -Be 'ok'
        (Get-Cell (New-StaticPlan @{ WebDir = 'creatable' }) 'Estado del servidor' 'Carpeta').Level | Should -Be 'ok'
    }

    It "una carpeta ajena bloquea con el chown de la preparación" {
        $cell = Get-Cell (New-StaticPlan @{ WebDir = 'not-writable' }) 'Estado del servidor' 'Carpeta'
        $cell.Level | Should -Be 'error'
        $cell.Text | Should -Match 'sudo chown -R "deploy:deploy" /var/www/web'
    }

    It "una carpeta que no existe ni se puede crear bloquea con el install -d de la preparación" {
        $cell = Get-Cell (New-StaticPlan @{ WebDir = 'missing'; DeployGroup = 'usuarios del dominio' }) 'Estado del servidor' 'Carpeta'
        $cell.Level | Should -Be 'error'
        $cell.Text | Should -Match 'sudo install -d -o "deploy" -g "usuarios del dominio" -m 755 /var/www/web'
    }

    It "un site existente no se anuncia como creación" {
        ((New-StaticPlan).Actions -join "`n") | Should -Not -Match 'Crear configuración nginx'
    }

    It "avisa si el site escucha en otro puerto" {
        (Get-Cell (New-StaticPlan @{ NginxPorts = @(443) }) 'Estado del servidor' 'Puerto').Level | Should -Be 'warn'
    }

    It "avisa si se vuelve a publicar el release que ya sirve current" {
        (Get-Cell (New-StaticPlan @{ Current = 'v2.4.30+abc1234'; Release = 'exists' }) 'Estado del servidor' 'Current').Level | Should -Be 'warn'
    }

    It "un árbol sucio es aviso en el plan, no bloqueo" {
        $plan = New-StaticPlan -Identity ([pscustomobject]@{ ReleaseId = 'v2.4.30+abc1234-dirty'; InGitRepo = $true; Dirty = $true })
        (Get-Cell $plan 'Configuración local' 'Árbol git').Level | Should -Be 'warn'
        @(Get-DeployPlanBlocker -Plan $plan).Count | Should -Be 0
    }

    It "muestra solo los nombres de las variables, nunca los valores" {
        $be = [pscustomobject]@{ Path = 'C:\p\.env.uat'; Vars = [ordered]@{ NEXT_PUBLIC_API_URL = 'https://api.example.test' }; SecretLikeKeys = @() }
        $cell = Get-Cell (New-StaticPlan -BuildEnv $be) 'Configuración local' 'Variables'
        $cell.Text | Should -Match 'NEXT_PUBLIC_API_URL \(de \.env\.uat\)'
        $cell.Text | Should -Not -Match 'api\.example\.test'
    }

    It "termina verificando el release en el puerto" {
        ((New-StaticPlan).Actions)[-1] | Should -Be 'Verificar que el puerto 4100 sirve v2.4.30+abc1234'
    }
}
