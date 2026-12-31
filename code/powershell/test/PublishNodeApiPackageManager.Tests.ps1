# PublishNodeApiPackageManager.Tests.ps1
# Issue #191: Publish-NodeApi elige el gestor de paquetes por el campo packageManager.
#
# Sin el campo, o con npm@..., todo sigue como antes (npm ci). Con pnpm@X.Y.Z (X >= 10) el
# artefacto se arma con pnpm, en esa versión exacta: npm no lee pnpm-lock.yaml, no aplica los
# patchedDependencies ni resuelve workspace:*, y el release saldría con dependencias que nadie
# probó, sin un error. Cualquier otro valor (yarn, bun, pnpm 9, un rango, un tag, un sufijo
# +sha) es un bloqueante del plan, y -Apply se niega antes de compilar, conectarse o subir nada.
#
# Aquí se prueba la elección, el plan y el árbol limpio. El pipeline (pnpm install, deploy,
# parches, workspaces) lo prueban BuildNodeApiPackage.container.test.sh y
# PublishNodeApiBuild.container.test.ps1.

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"
    . "$PSScriptRoot/../Private/ConvertTo-WSLPath.ps1"
    . "$PSScriptRoot/../Private/NodeApiBuild.ps1"

    function New-TempDir([string]$Prefix) {
        $p = Join-Path ([IO.Path]::GetTempPath()) "$Prefix-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        New-Item -ItemType Directory -Path $p -Force | Out-Null
        return (Resolve-Path -LiteralPath $p).Path
    }

    # Un repositorio git con los archivos dados (ruta relativa -> contenido), en un commit.
    function New-Repo([hashtable]$Files, [string]$Root) {
        if (-not $Root) { $Root = New-TempDir 't191-repo' }
        foreach ($rel in $Files.Keys) {
            $f = Join-Path $Root $rel
            New-Item -ItemType Directory -Path (Split-Path $f -Parent) -Force | Out-Null
            [IO.File]::WriteAllText($f, $Files[$rel])
        }
        & git -C $Root init -q
        & git -C $Root config user.email 't@example.test'
        & git -C $Root config user.name 't'
        & git -C $Root config core.autocrlf false
        & git -C $Root add -A 2>$null
        & git -C $Root commit -q -m init
        return $Root
    }

    function Pkg([string]$Name, $PackageManager) {
        $o = [ordered]@{ name = $Name; version = '1.0.0' }
        if ($null -ne $PackageManager) { $o.packageManager = $PackageManager }
        return ($o | ConvertTo-Json -Compress)
    }

    function Same([string]$A, [string]$B) {
        (([IO.Path]::GetFullPath($A)).TrimEnd('\', '/')) | Should -Be (([IO.Path]::GetFullPath($B)).TrimEnd('\', '/'))
    }
}

Describe "Resolve-NodeApiPackageManager — el campo packageManager más cercano" {

    AfterEach { if ($script:r) { Remove-Item -Recurse -Force $script:r -ErrorAction SilentlyContinue }; $script:r = $null }

    It "sin el campo: npm, como antes, y se archiva el subárbol del componente" {
        $script:r = New-Repo @{ 'package.json' = (Pkg 'api' $null) }
        $pm = Resolve-NodeApiPackageManager -ProjectRoot $script:r
        $pm.Error | Should -BeNullOrEmpty
        $pm.Name | Should -Be 'npm'
        $pm.Spec | Should -Be 'npm'
        $pm.DeclaredIn | Should -BeNullOrEmpty
        $pm.Component | Should -Be '.'
        Same $pm.ArchiveRoot $script:r
    }

    It "npm@... : npm, como antes (la versión no se instala), y dice qué archivo lo declara" {
        $script:r = New-Repo @{ 'package.json' = (Pkg 'root' 'npm@10.9.0'); 'apps/api/package.json' = (Pkg 'api' $null) }
        $api = Join-Path $script:r 'apps/api'
        $pm = Resolve-NodeApiPackageManager -ProjectRoot $api
        $pm.Error | Should -BeNullOrEmpty
        $pm.Name | Should -Be 'npm'
        $pm.Spec | Should -Be 'npm'
        $pm.Value | Should -Be 'npm@10.9.0'
        $pm.DeclaredIn | Should -Be 'package.json'
        $pm.Component | Should -Be '.'
        Same $pm.ArchiveRoot $api
    }

    It "pnpm@X.Y.Z con X >= 10, en la raíz del workspace: pnpm, esa versión, el repositorio entero y el componente" {
        $script:r = New-Repo @{ 'package.json' = (Pkg 'root' 'pnpm@10.34.10'); 'apps/api/package.json' = (Pkg 'api' $null) }
        $pm = Resolve-NodeApiPackageManager -ProjectRoot (Join-Path $script:r 'apps/api')
        $pm.Error | Should -BeNullOrEmpty
        $pm.Name | Should -Be 'pnpm'
        $pm.Version | Should -Be '10.34.10'
        $pm.Spec | Should -Be 'pnpm@10.34.10'
        $pm.DeclaredIn | Should -Be 'package.json'
        $pm.Component | Should -Be 'apps/api'
        Same $pm.ArchiveRoot $script:r
    }

    It "pnpm 12 también es pnpm" {
        $script:r = New-Repo @{ 'package.json' = (Pkg 'api' 'pnpm@12.31.0') }
        $pm = Resolve-NodeApiPackageManager -ProjectRoot $script:r
        $pm.Spec | Should -Be 'pnpm@12.31.0'
        $pm.Component | Should -Be '.'
        Same $pm.ArchiveRoot $script:r
    }

    It "gana el package.json más cercano que tiene el campo: el del componente sobre el de la raíz" {
        $script:r = New-Repo @{ 'package.json' = (Pkg 'root' 'yarn@4.1.0'); 'apps/api/package.json' = (Pkg 'api' 'pnpm@10.34.10') }
        $pm = Resolve-NodeApiPackageManager -ProjectRoot (Join-Path $script:r 'apps/api')
        $pm.Error | Should -BeNullOrEmpty
        $pm.Spec | Should -Be 'pnpm@10.34.10'
        $pm.DeclaredIn | Should -Be 'apps/api/package.json'
    }

    It "un package.json intermedio sin el campo no corta la búsqueda" {
        $script:r = New-Repo @{
            'package.json'                 = (Pkg 'root' 'pnpm@10.34.10')
            'services/package.json'        = (Pkg 'services' $null)
            'services/api/package.json'    = (Pkg 'api' $null)
        }
        $pm = Resolve-NodeApiPackageManager -ProjectRoot (Join-Path $script:r 'services/api')
        $pm.DeclaredIn | Should -Be 'package.json'
        $pm.Component | Should -Be 'services/api'
    }

    It "no sale del repositorio: un package.json por encima de la raíz del repo no cuenta" {
        $outer = New-TempDir 't191-outer'
        try {
            [IO.File]::WriteAllText((Join-Path $outer 'package.json'), (Pkg 'outer' 'pnpm@10.34.10'))
            $repo = Join-Path $outer 'repo'
            New-Item -ItemType Directory -Path $repo | Out-Null
            New-Repo @{ 'package.json' = (Pkg 'api' $null) } -Root $repo | Out-Null
            $pm = Resolve-NodeApiPackageManager -ProjectRoot $repo
            $pm.Name | Should -Be 'npm'
            $pm.DeclaredIn | Should -BeNullOrEmpty
        } finally { Remove-Item -Recurse -Force $outer -ErrorAction SilentlyContinue }
    }

    It "valor no admitido '<Value>': error que nombra el archivo, el campo y un ejemplo" -TestCases @(
        @{ Value = 'yarn@4.1.0' }
        @{ Value = 'bun@1.1.0' }
        @{ Value = 'pnpm@9.15.4' }
        @{ Value = 'pnpm@^10.0.0' }
        @{ Value = 'pnpm@10' }
        @{ Value = 'pnpm@10.34' }
        @{ Value = 'pnpm@latest' }
        @{ Value = 'pnpm@10.34.10+sha512.abcdef' }
        @{ Value = 'pnpm@10.34.10-rc.1' }
        @{ Value = 'pnpm' }
        @{ Value = '' }
    ) {
        param($Value)
        $script:r = New-Repo @{ 'package.json' = (Pkg 'root' $Value); 'apps/api/package.json' = (Pkg 'api' $null) }
        $pm = Resolve-NodeApiPackageManager -ProjectRoot (Join-Path $script:r 'apps/api')
        $pm.Name | Should -BeNullOrEmpty
        $pm.Error | Should -Match ([regex]::Escape('package.json'))
        $pm.Error | Should -Match 'packageManager'
        $pm.Error | Should -Match ([regex]::Escape("`"$Value`""))
        $pm.Error | Should -Match ([regex]::Escape('"packageManager": "pnpm@10.34.10"'))
        $pm.DeclaredIn | Should -Be 'package.json'
    }

    It "un valor que no es texto también es un error" {
        $script:r = New-Repo @{ 'package.json' = '{"name":"api","version":"1.0.0","packageManager":10}' }
        $pm = Resolve-NodeApiPackageManager -ProjectRoot $script:r
        $pm.Name | Should -BeNullOrEmpty
        $pm.Error | Should -Match 'packageManager'
        $pm.Error | Should -Match '10'
    }
}

Describe "El plan con pnpm: el commit, el árbol, la versión, el archivo y los comandos" {

    BeforeAll {
        $script:pnpm = [pscustomobject]@{ Name = 'pnpm'; Version = '10.34.10'; Spec = 'pnpm@10.34.10'; Value = 'pnpm@10.34.10'
            DeclaredIn = 'package.json'; Component = 'apps/api'; ArchiveRoot = 'X'; Error = $null }
        $script:npmNone = [pscustomobject]@{ Name = 'npm'; Version = ''; Spec = 'npm'; Value = $null
            DeclaredIn = $null; Component = '.'; ArchiveRoot = 'X'; Error = $null }
        $script:npmDecl = [pscustomobject]@{ Name = 'npm'; Version = ''; Spec = 'npm'; Value = 'npm@10.9.0'
            DeclaredIn = 'package.json'; Component = '.'; ArchiveRoot = 'X'; Error = $null }
    }

    It "Origen con pnpm: el commit, el repositorio entero con el componente, pnpm y su versión, y el archivo" {
        $o = Get-NodeApiOriginText -Commit 'abc1234' -Location 'WSL (Ubuntu)' -PackageManager $script:pnpm
        $o | Should -Match '^commit abc1234 \(HEAD\)'
        $o | Should -Match 'repositorio entero'
        $o | Should -Match 'apps/api'
        $o | Should -Match 'pnpm 10\.34\.10'
        $o | Should -Match 'packageManager de package\.json'
        $o | Should -Match 'WSL \(Ubuntu\)'
    }

    It "Origen con npm: empieza como antes y dice npm, con o sin el campo" {
        $a = Get-NodeApiOriginText -Commit 'abc1234' -Location 'WSL (Ubuntu)' -PackageManager $script:npmNone
        $a | Should -Match '^commit abc1234 \(HEAD\), se arma en WSL \(Ubuntu\)'
        $a | Should -Match 'npm \(sin packageManager\)'
        $b = Get-NodeApiOriginText -Commit 'abc1234' -Location 'WSL (Ubuntu)' -PackageManager $script:npmDecl
        $b | Should -Match 'npm@10\.9\.0'
        $b | Should -Match 'package\.json'
    }

    It "build:true con pnpm: los comandos exactos, en la carpeta del componente" {
        $all = (Get-NodeApiBuildPlanSteps -Build $true -Commit 'abc1234' -Location 'WSL (Ubuntu)' -Entrypoint 'dist/main.js' -PackageManager $script:pnpm) -join "`n"
        $all | Should -Match 'abc1234'
        $all | Should -Match 'git archive de HEAD'
        $all | Should -Match 'repositorio entero'
        $all | Should -Match ([regex]::Escape('npm install --prefix <tmp>/pm pnpm@10.34.10'))
        $all | Should -Match ([regex]::Escape('pnpm install --frozen-lockfile'))
        $all | Should -Match ([regex]::Escape('pnpm run build'))
        $all | Should -Match ([regex]::Escape('pnpm --filter . deploy --prod --config.force-legacy-deploy=false <tmp>/prod'))
        $all | Should -Match 'En apps/api'
        $all | Should -Match 'dist/main\.js'
        $all | Should -Not -Match 'npm ci'
    }

    It "build:false con pnpm: la instalación congelada y el deploy, sin build" {
        $all = (Get-NodeApiBuildPlanSteps -Build $false -Commit 'abc1234' -Location 'WSL (Ubuntu)' -Entrypoint 'server.js' -PackageManager $script:pnpm) -join "`n"
        $all | Should -Match ([regex]::Escape('pnpm install --frozen-lockfile'))
        $all | Should -Match ([regex]::Escape('pnpm --filter . deploy --prod --config.force-legacy-deploy=false <tmp>/prod'))
        $all | Should -Not -Match 'pnpm run build'
        $all | Should -Not -Match 'npm ci'
    }

    It "con npm los pasos no cambian" {
        $all = (Get-NodeApiBuildPlanSteps -Build $true -Commit 'abc1234' -Location 'WSL (Ubuntu)' -Entrypoint 'dist/main.js' -PackageManager $script:npmNone) -join "`n"
        $all | Should -Match 'npm ci \(con devDependencies\) \+ npm run build, y npm ci --omit=dev'
        $all | Should -Not -Match 'pnpm'
    }
}

Describe "Publish-NodeApi con packageManager (el cmdlet, con el servidor simulado)" {

    BeforeAll {
        Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force
        # Un workspace: la API en apps/api, el lockfile y los parches en la raíz.
        function New-Workspace($PackageManager) {
            New-Repo @{
                'package.json'             = (Pkg 'ws-root' $PackageManager)
                'pnpm-lock.yaml'           = "lockfileVersion: '9.0'`n"
                'pnpm-workspace.yaml'      = "packages:`n  - apps/*`n"
                'patches/x.patch'          = "patch`n"
                'apps/api/package.json'    = (Pkg 'api' $null)
                'apps/api/server.js'       = "console.log('x')`n"
                'apps/api/publish.yaml'    = "runtime:`n  processManager: pm2`n  build: false`n  entrypoint: server.js`n"
                'apps/api/.gitignore'      = ".env`n"
            }
        }
    }

    BeforeEach {
        $script:prevAlias = $env:MACSS_DEPLOY_SSH_ALIAS
    }
    AfterEach {
        if ($script:r) { Remove-Item -Recurse -Force $script:r -ErrorAction SilentlyContinue }
        $script:r = $null
        $env:MACSS_DEPLOY_SSH_ALIAS = $script:prevAlias
    }

    It "-Apply con un packageManager no admitido se niega antes de compilar, conectarse o subir nada" {
        $script:r = New-Workspace 'yarn@4.1.0'
        $api = Join-Path $script:r 'apps/api'
        [IO.File]::WriteAllText((Join-Path $api '.env'), "MACSS_DEPLOY_SSH_ALIAS=t191-target`nPORT=3191`n")
        InModuleScope macss-devops -Parameters @{ Api = $api } {
            param($Api)
            Mock Read-SSHConfig { throw 'no debía leer la configuración ssh' }
            Mock Invoke-RemoteScriptCapture { throw 'no debía conectarse' }
            Mock Invoke-RemoteCopy { throw 'no debía subir' }
            Mock Invoke-RemoteScript { throw 'no debía ejecutar' }
            Mock Invoke-NodeApiLinuxBuild { throw 'no debía compilar' }
            Mock Confirm-MacssChange { throw 'no debía confirmar' }
            Push-Location $Api
            try {
                { Publish-NodeApi -Apply -AutoApprove 6>$null } |
                    Should -Throw -ExpectedMessage '*package.json*packageManager*"yarn@4.1.0"*"packageManager": "pnpm@10.34.10"*'
            } finally { Pop-Location }
            Should -Invoke Read-SSHConfig -Times 0 -Exactly
            Should -Invoke Invoke-RemoteScriptCapture -Times 0 -Exactly
            Should -Invoke Invoke-RemoteCopy -Times 0 -Exactly
            Should -Invoke Invoke-NodeApiLinuxBuild -Times 0 -Exactly
        }
    }

    It "pnpm: un cambio sin commitear fuera del componente (un parche en la raíz) hace que -Apply se niegue" {
        $script:r = New-Workspace 'pnpm@10.34.10'
        $api = Join-Path $script:r 'apps/api'
        [IO.File]::WriteAllText((Join-Path $api '.env'), "MACSS_DEPLOY_SSH_ALIAS=t191-target`nPORT=3191`n")
        [IO.File]::WriteAllText((Join-Path $script:r 'patches/x.patch'), "patch edited`n")
        InModuleScope macss-devops -Parameters @{ Api = $api } {
            param($Api)
            Mock Read-SSHConfig { throw 'GUARD-PASSED' }
            Mock Invoke-NodeApiLinuxBuild { throw 'no debía compilar' }
            Push-Location $Api
            try {
                { Publish-NodeApi -Apply -AutoApprove 6>$null } |
                    Should -Throw -ExpectedMessage '*cambios sin commitear*-AllowDirty*'
                # Con -AllowDirty pasa el guard y sigue (aquí, hasta la configuración ssh simulada).
                { Publish-NodeApi -Apply -AutoApprove -AllowDirty 6>$null 3>$null } |
                    Should -Throw -ExpectedMessage 'GUARD-PASSED'
            } finally { Pop-Location }
            Should -Invoke Invoke-NodeApiLinuxBuild -Times 0 -Exactly
        }
    }

    It "npm: el mismo cambio fuera del componente no cuenta (el guard sigue acotado al componente)" {
        $script:r = New-Workspace $null
        $api = Join-Path $script:r 'apps/api'
        [IO.File]::WriteAllText((Join-Path $api '.env'), "MACSS_DEPLOY_SSH_ALIAS=t191-target`nPORT=3191`n")
        [IO.File]::WriteAllText((Join-Path $script:r 'patches/x.patch'), "patch edited`n")
        InModuleScope macss-devops -Parameters @{ Api = $api } {
            param($Api)
            Mock Read-SSHConfig { throw 'GUARD-PASSED' }
            Push-Location $Api
            try {
                { Publish-NodeApi -Apply -AutoApprove 6>$null } | Should -Throw -ExpectedMessage 'GUARD-PASSED'
            } finally { Pop-Location }
        }
    }

    Context "-Plan" {
        BeforeAll {
            $script:planOf = {
                param([string]$Api)
                InModuleScope macss-devops -Parameters @{ Api = $Api } {
                    param($Api)
                    Mock Read-SSHConfig { @{ HostName = '127.0.0.1'; User = 'deploy'; Port = 22; IdentityFile = 'k' } }
                    Mock Get-NodeApiBuildEnvironment { [pscustomobject]@{ Strategy = 'native'; Distro = ''; Where = 'este equipo (Linux)'
                        Location = 'un directorio temporal de Linux (mktemp -d)'; Error = $null } }
                    Mock Get-NodeApiBuildNodeVersion { [pscustomobject]@{ Version = '22.24.0'; Major = 22 } }
                    Mock Invoke-RemoteCopy { }
                    Mock ssh { 'CURRENT:none'; 'RELEASE:new'; 'SERVICE:none'; 'NODE:v22.24.0' }
                    Mock Invoke-NodeApiLinuxBuild { throw 'el plan no compila' }
                    Push-Location $Api
                    try { Publish-NodeApi -Plan 6>&1 | Out-String } finally { Pop-Location }
                }
            }
        }

        It "pnpm: la fila Origen dice la versión y el archivo que la declara; los pasos, los comandos" {
            $script:r = New-Workspace 'pnpm@10.34.10'
            $api = Join-Path $script:r 'apps/api'
            [IO.File]::WriteAllText((Join-Path $api '.env'), "MACSS_DEPLOY_SSH_ALIAS=t191-target`nPORT=3191`n")
            $plan = & $script:planOf $api
            $plan | Should -Match 'Origen:\s+commit [0-9a-f]{7} \(HEAD\), el repositorio entero'
            $plan | Should -Match 'apps/api'
            $plan | Should -Match 'pnpm 10\.34\.10 \(packageManager de package\.json\)'
            $plan | Should -Match ([regex]::Escape('pnpm install --frozen-lockfile'))
            $plan | Should -Match ([regex]::Escape('pnpm --filter . deploy --prod --config.force-legacy-deploy=false <tmp>/prod'))
            $plan | Should -Not -Match 'BLOQUEANTE'
        }

        It "un packageManager no admitido: bloqueante que nombra el archivo, el campo y un ejemplo" {
            $script:r = New-Workspace 'pnpm@9.15.4'
            $api = Join-Path $script:r 'apps/api'
            [IO.File]::WriteAllText((Join-Path $api '.env'), "MACSS_DEPLOY_SSH_ALIAS=t191-target`nPORT=3191`n")
            $plan = & $script:planOf $api
            $plan | Should -Match 'BLOQUEANTE: package\.json declara "packageManager": "pnpm@9\.15\.4"'
            $plan | Should -Match ([regex]::Escape('"packageManager": "pnpm@10.34.10"'))
            $plan | Should -Match '-Apply no procederá'
            $plan | Should -Not -Match 'npm ci'
        }

        It "pnpm con un cambio sin commitear fuera del componente: el plan lo avisa" {
            $script:r = New-Workspace 'pnpm@10.34.10'
            $api = Join-Path $script:r 'apps/api'
            [IO.File]::WriteAllText((Join-Path $api '.env'), "MACSS_DEPLOY_SSH_ALIAS=t191-target`nPORT=3191`n")
            [IO.File]::WriteAllText((Join-Path $script:r 'pnpm-lock.yaml'), "lockfileVersion: '9.0'`n# edited`n")
            $plan = & $script:planOf $api
            $plan | Should -Match 'AVISO:\s+el repositorio tiene cambios sin commitear'
            $plan | Should -Match '-dirty'
        }
    }
}
