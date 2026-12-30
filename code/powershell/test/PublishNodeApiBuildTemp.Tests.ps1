# PublishNodeApiBuildTemp.Tests.ps1
# Issue #189 (ADR 0031): build:true compila en una copia temporal del commit, en Linux.
#
# Antes, build:true corría `npm ci`, `npm run build` y `npm ci --omit=dev` en la carpeta del
# proyecto. Eso tenía tres consecuencias:
#
#   - `npm ci` borra node_modules antes de instalar. Con `npm run dev` corriendo, un .node abierto
#     no se puede borrar en Windows (EPERM): el despliegue fallaba a la mitad y dejaba
#     node_modules con 8 entradas y sin .bin, y el servidor local dejaba de responder.
#   - Aunque terminara bien, `npm ci --omit=dev` dejaba la carpeta sin las devDependencies.
#   - Desde Windows, los módulos nativos se compilaban para Windows y no cargaban en el servidor.
#
# Ahora build:true usa el mismo camino que build:false: `git archive` de HEAD, desempaquetado en
# un directorio temporal de Linux (WSL en Windows), y ahí se instala, se compila y se empaqueta.
#
# Las pruebas de la parte "Linux" ejecutan el script real (Build-NodeApiPackage.sh) con un
# proyecto de prueba cuyas dependencias son tarballs locales: npm ci no necesita la red. Necesitan
# un constructor Linux con node y npm (WSL en Windows, bash en Linux); sin él se omiten. En los
# runners de Windows de GitHub, WSL no tiene distribución, así que ahí también se omiten.

BeforeDiscovery {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"

    $script:hasLinuxBuilder = $false
    if ($env:OS -eq 'Windows_NT') {
        if ($env:GITHUB_ACTIONS -ne 'true' -and (Get-Command wsl.exe -ErrorAction SilentlyContinue) -and
            (Get-Command npm -ErrorAction SilentlyContinue)) {
            try {
                $d = Get-ValidWSLDistro 6>$null
                & wsl.exe -d $d -- bash -c 'command -v node >/dev/null && command -v npm >/dev/null' 2>$null | Out-Null
                $script:hasLinuxBuilder = ($LASTEXITCODE -eq 0)
            } catch { $script:hasLinuxBuilder = $false }
        }
    } else {
        $script:hasLinuxBuilder = [bool]((Get-Command bash -ErrorAction SilentlyContinue) -and
                                         (Get-Command npm -ErrorAction SilentlyContinue))
    }
}

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"
    . "$PSScriptRoot/../Private/ConvertTo-WSLPath.ps1"
    . "$PSScriptRoot/../Private/NodeApiBuild.ps1"
    $script:Cmdlet = Get-Content "$PSScriptRoot/../Functions/Publish-NodeApi.ps1" -Raw

    function New-TempDir([string]$Prefix) {
        $p = Join-Path ([IO.Path]::GetTempPath()) "$Prefix-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        New-Item -ItemType Directory -Path $p -Force | Out-Null
        return $p
    }

    function New-GitRepo([string]$Path) {
        & git -C $Path init -q
        & git -C $Path config user.email 't@example.test'
        & git -C $Path config user.name 't'
        & git -C $Path config core.autocrlf false
    }

    # Bytes de cabecera de cada formato de binario: con eso basta para el chequeo de ELF.
    function Get-MagicBytes([string]$Kind) {
        switch ($Kind) {
            'elf'   { [byte[]](0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, 0) + [byte[]](1..24) }
            'pe'    { [byte[]](0x4d, 0x5a, 0x90, 0) + [byte[]](1..28) }
            'macho' { [byte[]](0xcf, 0xfa, 0xed, 0xfe) + [byte[]](1..28) }
        }
    }

    # Un paquete npm como tarball local: npm ci lo instala sin red.
    function New-VendorPackage([string]$Dest, [string]$Name, [hashtable]$Files) {
        $stage = New-TempDir 'd189-pkg'
        try {
            $pkgDir = Join-Path $stage 'package'
            New-Item -ItemType Directory -Path $pkgDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $pkgDir 'package.json') "{`"name`":`"$Name`",`"version`":`"1.0.0`",`"main`":`"index.js`"}"
            Set-Content -LiteralPath (Join-Path $pkgDir 'index.js') "module.exports = '$Name';"
            foreach ($rel in $Files.Keys) {
                $f = Join-Path $pkgDir $rel
                New-Item -ItemType Directory -Path (Split-Path $f -Parent) -Force | Out-Null
                [IO.File]::WriteAllBytes($f, (Get-MagicBytes $Files[$rel]))
            }
            Push-Location $stage
            try { & tar -czf "$Name-1.0.0.tgz" package } finally { Pop-Location }
            Move-Item -LiteralPath (Join-Path $stage "$Name-1.0.0.tgz") -Destination $Dest
        } finally { Remove-Item -Recurse -Force $stage -ErrorAction SilentlyContinue }
    }

    # Proyecto "TypeScript" de prueba. El build es un script de node (sin tsc, para no depender de
    # la red) que usa una devDependency y escribe el entrypoint. Tiene una dependencia con un .node.
    function New-BuildFixture {
        param(
            [hashtable]$NativeFiles = @{ 'build/Release/addon.node' = 'elf' },
            [string]$BuildWrites = 'dist/main.js',
            [string]$BuildCommand = 'node build.js',
            [hashtable]$ExtraFiles = @{},
            [switch]$AutoCrlf
        )
        $root = New-TempDir 'd189-proj'
        New-Item -ItemType Directory -Path (Join-Path $root 'vendor'), (Join-Path $root 'src') -Force | Out-Null
        New-VendorPackage -Dest (Join-Path $root 'vendor') -Name 'fake-native' -Files $NativeFiles
        New-VendorPackage -Dest (Join-Path $root 'vendor') -Name 'dev-only' -Files @{}
        Set-Content -LiteralPath (Join-Path $root 'package.json') (@(
            '{'
            '  "name": "demo-build", "version": "1.2.3",'
            "  `"scripts`": { `"build`": `"$BuildCommand`" },"
            '  "dependencies": { "fake-native": "file:vendor/fake-native-1.0.0.tgz" },'
            '  "devDependencies": { "dev-only": "file:vendor/dev-only-1.0.0.tgz" }'
            '}'
        ) -join "`n")
        Set-Content -LiteralPath (Join-Path $root 'build.js') (@(
            'const fs = require("fs"), path = require("path");'
            'require("dev-only");'
            "const out = path.join(__dirname, '$BuildWrites');"
            'fs.mkdirSync(path.dirname(out), { recursive: true });'
            'fs.writeFileSync(out, "module.exports = \"built from the commit\";\n");'
        ) -join "`n")
        Set-Content -LiteralPath (Join-Path $root 'tsconfig.json') '{}'
        Set-Content -LiteralPath (Join-Path $root 'src/main.ts') 'export {};'
        Set-Content -LiteralPath (Join-Path $root '.gitignore') @('node_modules/', 'dist/', '.env', 'generated.txt')
        Push-Location $root
        try { & npm install --package-lock-only --ignore-scripts --no-audit --no-fund --offline 2>&1 | Out-Null }
        finally { Pop-Location }
        if (-not (Test-Path (Join-Path $root 'package-lock.json'))) { throw 'No se generó package-lock.json.' }
        foreach ($rel in $ExtraFiles.Keys) {
            $f = Join-Path $root $rel
            New-Item -ItemType Directory -Path (Split-Path $f -Parent) -Force | Out-Null
            [IO.File]::WriteAllText($f, $ExtraFiles[$rel])
        }
        New-GitRepo $root
        # El valor de este equipo (Windows): git archive convertiría los fines de línea a CRLF.
        if ($AutoCrlf) { & git -C $root config core.autocrlf true }
        & git -C $root add -A 2>$null
        & git -C $root commit -q -m init
        return $root
    }

    # Lo que el desarrollador tiene en su carpeta: dependencias instaladas para Windows, un dist
    # viejo y archivos generados. Nada de esto está versionado.
    function Add-LocalWorkState([string]$Root) {
        $nm = Join-Path $Root 'node_modules/fake-native/build/Release'
        New-Item -ItemType Directory -Path $nm, (Join-Path $Root 'node_modules/.bin'), (Join-Path $Root 'dist') -Force | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $nm 'addon.node'), (Get-MagicBytes 'pe'))
        Set-Content -LiteralPath (Join-Path $Root 'node_modules/.bin/tool') 'local tool'
        Set-Content -LiteralPath (Join-Path $Root 'node_modules/dev-only.txt') 'dev dependency installed locally'
        Set-Content -LiteralPath (Join-Path $Root 'dist/main.js') 'STALE local build'
        Set-Content -LiteralPath (Join-Path $Root 'generated.txt') 'generated locally'
    }

    # Huella de la carpeta: ruta relativa y SHA-256 de cada archivo. Se excluye .git: `git status`
    # puede refrescar el índice, y eso no es parte del proyecto.
    function Get-TreeFingerprint([string]$Root) {
        $base = (Resolve-Path -LiteralPath $Root).Path.TrimEnd('\', '/')
        @(Get-ChildItem -LiteralPath $base -Recurse -File -Force |
            Where-Object { $_.FullName.Substring($base.Length) -notmatch '^[\\/]\.git([\\/]|$)' } |
            ForEach-Object { '{0}  {1}' -f ($_.FullName.Substring($base.Length + 1) -replace '\\', '/'), (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash } |
            Sort-Object)
    }

    function Get-TarEntries([string]$Tarball) {
        Push-Location (Split-Path $Tarball -Parent)
        try { @(& tar -tzf (Split-Path $Tarball -Leaf)) | ForEach-Object { $_ -replace '^\./', '' } | Where-Object { $_ } }
        finally { Pop-Location }
    }

    function Get-TarFileText([string]$Tarball, [string]$Entry) {
        $out = New-TempDir 'd189-x'
        try {
            Push-Location (Split-Path $Tarball -Parent)
            try { & tar -xzf (Split-Path $Tarball -Leaf) -C $out } finally { Pop-Location }
            return (Get-Content -LiteralPath (Join-Path $out $Entry) -Raw)
        } finally { Remove-Item -Recurse -Force $out -ErrorAction SilentlyContinue }
    }

    function New-OutTarball { Join-Path ([IO.Path]::GetTempPath()) "d189-out-$([guid]::NewGuid().ToString('N').Substring(0,8)).tar.gz" }
}

Describe "Resolve-ReleaseIdentity -FromHead — el release sale de HEAD, con build:true y con build:false" {

    BeforeEach {
        $script:repo = New-TempDir 'd189-src'
        New-GitRepo $script:repo
        Set-Content -LiteralPath (Join-Path $script:repo 'a.txt') 'hello'
        & git -C $script:repo add -A
        & git -C $script:repo commit -q -m init
        $script:sha = "$(& git -C $script:repo rev-parse --short HEAD)".Trim()
    }
    AfterEach { Remove-Item -Recurse -Force $script:repo -ErrorAction SilentlyContinue }

    It "árbol limpio: el release es v{version}+{commit}" {
        $r = Resolve-ReleaseIdentity -FromHead -ProjectRoot $script:repo -Version '1.2.3'
        $r.ReleaseId | Should -Be "v1.2.3+$($script:sha)"
        $r.Commit    | Should -Be $script:sha
        $r.GitSha    | Should -Be $script:sha
        $r.Dirty     | Should -BeFalse
    }

    It "árbol sucio: falla y dice que se despliega HEAD y cómo seguir" {
        Set-Content -LiteralPath (Join-Path $script:repo 'a.txt') 'changed'
        { Resolve-ReleaseIdentity -FromHead -ProjectRoot $script:repo -Version '1.2.3' } |
            Should -Throw -ExpectedMessage '*cambios sin commitear*HEAD*-AllowDirty*'
    }

    It "un archivo nuevo sin commitear también es árbol sucio" {
        Set-Content -LiteralPath (Join-Path $script:repo 'nuevo.ts') 'x'
        { Resolve-ReleaseIdentity -FromHead -ProjectRoot $script:repo -Version '1.2.3' } | Should -Throw
    }

    It "-AllowDirty: despliega HEAD, marca el release -dirty y avisa que los cambios no van" {
        Set-Content -LiteralPath (Join-Path $script:repo 'a.txt') 'changed'
        $r = Resolve-ReleaseIdentity -FromHead -ProjectRoot $script:repo -Version '1.2.3' -AllowDirty -WarningVariable w 3>$null
        $r.ReleaseId | Should -Be "v1.2.3+$($script:sha)-dirty"
        $r.Commit    | Should -Be $script:sha
        $r.Dirty     | Should -BeTrue
        "$w" | Should -Match 'no van en el release'
    }

    It "-Lenient (el plan): no falla, marca -dirty" {
        Set-Content -LiteralPath (Join-Path $script:repo 'a.txt') 'changed'
        $r = Resolve-ReleaseIdentity -FromHead -ProjectRoot $script:repo -Version '1.2.3' -Lenient
        $r.ReleaseId | Should -Be "v1.2.3+$($script:sha)-dirty"
        $r.Dirty     | Should -BeTrue
    }

    It "sin repositorio git: falla, porque no hay commit del cual compilar" {
        $noGit = New-TempDir 'd189-nogit'
        try {
            { Resolve-ReleaseIdentity -FromHead -ProjectRoot $noGit -Version '1.2.3' } |
                Should -Throw -ExpectedMessage '*repositorio git*'
        } finally { Remove-Item -Recurse -Force $noGit -ErrorAction SilentlyContinue }
    }

    It "sin repositorio git, el plan (-Lenient) no falla: lo informa para mostrarlo como bloqueante" {
        $noGit = New-TempDir 'd189-nogit'
        try {
            $r = Resolve-ReleaseIdentity -FromHead -ProjectRoot $noGit -Version '1.2.3' -Lenient
            $r.InGitRepo | Should -BeFalse
            $r.ReleaseId | Should -Be 'v1.2.3'
            $r.Commit    | Should -BeNullOrEmpty
        } finally { Remove-Item -Recurse -Force $noGit -ErrorAction SilentlyContinue }
    }

    It "con repositorio, InGitRepo es verdadero" {
        (Resolve-ReleaseIdentity -FromHead -ProjectRoot $script:repo -Version '1.2.3').InGitRepo | Should -BeTrue
    }

    It "los archivos ignorados (node_modules, dist) no ensucian el árbol" {
        Set-Content -LiteralPath (Join-Path $script:repo '.gitignore') @('node_modules/', 'dist/')
        & git -C $script:repo add -A
        & git -C $script:repo commit -q -m ignore
        New-Item -ItemType Directory -Path (Join-Path $script:repo 'node_modules'), (Join-Path $script:repo 'dist') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:repo 'dist/main.js') 'x'
        (Resolve-ReleaseIdentity -FromHead -ProjectRoot $script:repo -Version '1.2.3').Dirty | Should -BeFalse
    }
}

Describe "Export-GitSubtreeTar — el árbol del commit tal como está versionado" {

    It "con core.autocrlf=true, un .sh sale con LF (git archive no convierte a CRLF)" {
        $repo = New-TempDir 'd189-crlf'
        $out = Join-Path ([IO.Path]::GetTempPath()) "d189-crlf-$([guid]::NewGuid().ToString('N').Substring(0,8)).tar"
        $x = New-TempDir 'd189-crlfx'
        try {
            New-GitRepo $repo
            & git -C $repo config core.autocrlf true
            [IO.File]::WriteAllText((Join-Path $repo 'run.sh'), "#!/usr/bin/env bash`nset -euo pipefail`necho ok`n")
            & git -C $repo add -A 2>$null
            & git -C $repo commit -q -m init
            Export-GitSubtreeTar -Path $repo -OutTar $out
            Push-Location (Split-Path $out -Parent)
            try { & tar -xf (Split-Path $out -Leaf) -C $x } finally { Pop-Location }
            [IO.File]::ReadAllText((Join-Path $x 'run.sh')) | Should -Not -Match "`r"
        } finally { Remove-Item -Recurse -Force $repo, $x, $out -ErrorAction SilentlyContinue }
    }
}

Describe "Get-NodeApiUntrackedNpmrc — un .npmrc que el build no va a ver" {

    BeforeEach {
        $script:repo = New-TempDir 'd189-npmrc'
        New-GitRepo $script:repo
        Set-Content -LiteralPath (Join-Path $script:repo 'package.json') '{}'
        & git -C $script:repo add -A
        & git -C $script:repo commit -q -m init
    }
    AfterEach { Remove-Item -Recurse -Force $script:repo -ErrorAction SilentlyContinue }

    It "gitignoreado: avisa que el build no lo ve y qué hacer" {
        Set-Content -LiteralPath (Join-Path $script:repo '.gitignore') '.npmrc'
        & git -C $script:repo add .gitignore
        & git -C $script:repo commit -q -m ignore
        Set-Content -LiteralPath (Join-Path $script:repo '.npmrc') 'registry=https://example.invalid/'
        $w = Get-NodeApiUntrackedNpmrc -ProjectRoot $script:repo -BuildWhere 'WSL (Ubuntu)'
        $w | Should -Match '\.npmrc'
        $w | Should -Match 'no lo ve'
        $w | Should -Match '~/\.npmrc'
        $w | Should -Match 'WSL \(Ubuntu\)'
    }

    It "versionado: no hay aviso" {
        Set-Content -LiteralPath (Join-Path $script:repo '.npmrc') 'save-exact=true'
        & git -C $script:repo add .npmrc
        & git -C $script:repo commit -q -m npmrc
        Get-NodeApiUntrackedNpmrc -ProjectRoot $script:repo -BuildWhere 'x' | Should -BeNullOrEmpty
    }

    It "sin .npmrc: no hay aviso" {
        Get-NodeApiUntrackedNpmrc -ProjectRoot $script:repo -BuildWhere 'x' | Should -BeNullOrEmpty
    }
}

Describe "El plan dice dónde y desde qué commit compila" {

    It "en Windows: WSL, en el sistema de archivos de Linux y no en /mnt/c" {
        Mock Get-ValidWSLDistro { 'Ubuntu' }
        $e = Get-NodeApiBuildEnvironment -HostOS Windows
        $e.Strategy | Should -Be 'wsl'
        $e.Distro   | Should -Be 'Ubuntu'
        $e.Where    | Should -Be 'WSL (Ubuntu)'
        $e.Location | Should -Match 'WSL \(Ubuntu\)'
        $e.Location | Should -Match 'Linux'
        $e.Location | Should -Match '/mnt/c'
        $e.Error    | Should -BeNullOrEmpty
    }

    It "en Windows sin WSL: el error, para que el plan lo muestre como bloqueante" {
        Mock Get-ValidWSLDistro { throw 'no hay distro' }
        $e = Get-NodeApiBuildEnvironment -HostOS Windows
        $e.Error | Should -Match 'WSL'
        $e.Error | Should -Match 'no hay distro'
    }

    It "en Linux: un directorio temporal de Linux, en este equipo" {
        $e = Get-NodeApiBuildEnvironment -HostOS Linux
        $e.Strategy | Should -Be 'native'
        $e.Where    | Should -Be 'este equipo (Linux)'
        $e.Location | Should -Match 'directorio temporal de Linux'
        $e.Error    | Should -BeNullOrEmpty
    }

    It "en macOS: no dice Linux; no sirve para armar, y lo dice" {
        $e = Get-NodeApiBuildEnvironment -HostOS macOS
        $e.Where    | Should -Match 'macOS'
        $e.Location | Should -Not -Match 'Linux \(|de Linux'
        $e.Error    | Should -Match 'macOS'
        $e.Error    | Should -Match 'Linux'
    }

    It "un solo helper para el lugar del build (sin dos funciones para el mismo dato)" {
        Get-Command Get-NodeApiBuildLocation -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        Get-Command Get-NodeApiBuildWhere -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        Get-Command Resolve-NodeApiSourceCommit -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }

    It "build:true: compila en una copia de HEAD, con los tres pasos de npm, y no toca la carpeta" {
        $steps = Get-NodeApiBuildPlanSteps -Build $true -Commit 'abc1234' -Location 'WSL (Ubuntu)' -Entrypoint 'dist/main.js'
        $all = $steps -join "`n"
        $all | Should -Match 'abc1234'
        $all | Should -Match 'git archive'
        $all | Should -Match 'WSL \(Ubuntu\)'
        $all | Should -Match 'npm ci'
        $all | Should -Match 'npm run build'
        $all | Should -Match 'npm ci --omit=dev'
        $all | Should -Match 'carpeta del proyecto no se toca'
        $all | Should -Match 'dist/main\.js'
        $all | Should -Match 'ELF'
    }

    It "build:false: también dice el commit y dónde se instala" {
        $all = (Get-NodeApiBuildPlanSteps -Build $false -Commit 'abc1234' -Location 'WSL (Ubuntu)' -Entrypoint 'server.js') -join "`n"
        $all | Should -Match 'abc1234'
        $all | Should -Match 'WSL \(Ubuntu\)'
        $all | Should -Match 'npm ci --omit=dev'
        $all | Should -Not -Match 'npm run build'
    }
}

Describe "Publish-NodeApi — cableado del build (#189)" {

    It "no ejecuta npm en la carpeta del proyecto" {
        # La causa del issue: '& npm ci' corría con el cwd del proyecto.
        $script:Cmdlet | Should -Not -Match '&\s*npm\b'
    }

    It "build:true y build:false compilan con el mismo helper, en Linux" {
        ([regex]::Matches($script:Cmdlet, 'Invoke-NodeApiLinuxBuild\b')).Count | Should -Be 1
    }

    It "-Apply y -Plan resuelven el commit con el mismo helper (el plan, sin fallar)" {
        $script:Cmdlet | Should -Match 'Resolve-ReleaseIdentity -FromHead[^\r\n]*-AllowDirty'
        $script:Cmdlet | Should -Match 'Resolve-ReleaseIdentity -FromHead[^\r\n]*-Lenient'
    }

    It "el plan muestra los pasos del build con el commit y el lugar" {
        $script:Cmdlet | Should -Match 'Get-NodeApiBuildPlanSteps'
        $script:Cmdlet | Should -Match 'Origen:'
    }

    It "sin repositorio git, el plan lo muestra como bloqueante" {
        $script:Cmdlet | Should -Match 'if \(-not \$source\.InGitRepo\)'
    }
}

Describe "Invoke-NodeApiLinuxBuild — compila en una copia temporal del commit, en Linux" -Skip:(-not $script:hasLinuxBuilder) {

    Context "build:true" {
        BeforeAll {
            $script:proj = New-BuildFixture
            Add-LocalWorkState $script:proj
            $script:before = Get-TreeFingerprint $script:proj
            $script:out = New-OutTarball

            # El caso del issue: un .node abierto por un proceso (npm run dev). En Windows no se
            # puede borrar mientras está abierto; si el build tocara node_modules, fallaría.
            $script:lock = $null
            if ($env:OS -eq 'Windows_NT') {
                $script:lock = [IO.File]::Open((Join-Path $script:proj 'node_modules/fake-native/build/Release/addon.node'),
                    [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
            }
            try {
                $script:buildOutput = Invoke-NodeApiLinuxBuild -ProjectRoot $script:proj -Mode build `
                    -Entrypoint 'dist/main.js' -OutTarball $script:out 6>&1 | Out-String
            } finally {
                if ($script:lock) { $script:lock.Dispose() }
            }
            $script:after = Get-TreeFingerprint $script:proj
            $script:entries = Get-TarEntries $script:out
        }
        AfterAll {
            Remove-Item -Recurse -Force $script:proj -ErrorAction SilentlyContinue
            Remove-Item -Force $script:out -ErrorAction SilentlyContinue
        }

        It "produce el tarball" { Test-Path $script:out | Should -BeTrue }

        It "la carpeta del proyecto queda idéntica: node_modules, dist y archivos generados" {
            $script:before.Count | Should -BeGreaterThan 5
            ($script:after -join "`n") | Should -Be ($script:before -join "`n")
        }

        It "compila en un directorio temporal de Linux, no en /mnt" {
            $script:buildOutput | Should -Match 'Build dir: /'
            $script:buildOutput | Should -Not -Match 'Build dir: /mnt/'
        }

        It "el tarball lleva el entrypoint compilado desde el commit, no el dist local" {
            $script:entries | Should -Contain 'dist/main.js'
            Get-TarFileText $script:out 'dist/main.js' | Should -Match 'built from the commit'
        }

        It "lleva package.json y las dependencias de producción, sin las de desarrollo" {
            $script:entries | Should -Contain 'package.json'
            $script:entries | Should -Contain 'node_modules/fake-native/package.json'
            ($script:entries | Where-Object { $_ -like 'node_modules/dev-only*' }) | Should -BeNullOrEmpty
        }

        It "el .node empaquetado es el de Linux (ELF), no el de la carpeta local" {
            $script:entries | Should -Contain 'node_modules/fake-native/build/Release/addon.node'
        }

        It "no lleva el fuente ni la configuración de build" {
            $script:entries | Should -Not -Contain 'src/main.ts'
            $script:entries | Should -Not -Contain 'tsconfig.json'
            $script:entries | Should -Not -Contain 'generated.txt'
        }
    }

    Context "chequeos antes de subir" {
        AfterEach {
            if ($script:p) { Remove-Item -Recurse -Force $script:p -ErrorAction SilentlyContinue }
            if ($script:o) { Remove-Item -Force $script:o -ErrorAction SilentlyContinue }
        }

        It "un .node que no es ELF falla, nombra el archivo, y no deja tarball" {
            $script:p = New-BuildFixture -NativeFiles @{ 'build/Release/addon.node' = 'pe' }
            $script:o = New-OutTarball
            { Invoke-NodeApiLinuxBuild -ProjectRoot $script:p -Mode build -Entrypoint 'dist/main.js' -OutTarball $script:o 6>$null } |
                Should -Throw -ExpectedMessage '*node_modules/fake-native/build/Release/addon.node*ELF*'
            Test-Path $script:o | Should -BeFalse
        }

        It "un binario precompilado para otra plataforma (prebuilds/win32-x64) no bloquea" {
            $script:p = New-BuildFixture -NativeFiles @{
                'build/Release/addon.node'               = 'elf'
                'prebuilds/win32-x64/node.napi.node'     = 'pe'
                'prebuilds/darwin-x64+arm64/node.napi.node' = 'macho'
            }
            $script:o = New-OutTarball
            Invoke-NodeApiLinuxBuild -ProjectRoot $script:p -Mode build -Entrypoint 'dist/main.js' -OutTarball $script:o 6>$null
            Test-Path $script:o | Should -BeTrue
        }

        It "un build que no produce el entrypoint falla con un mensaje claro, y no deja tarball" {
            $script:p = New-BuildFixture -BuildWrites 'out/index.js'
            $script:o = New-OutTarball
            { Invoke-NodeApiLinuxBuild -ProjectRoot $script:p -Mode build -Entrypoint 'dist/main.js' -OutTarball $script:o 6>$null } |
                Should -Throw -ExpectedMessage "*entrypoint 'dist/main.js'*"
            Test-Path $script:o | Should -BeFalse
        }

        It "build:false sigue empaquetando el fuente de HEAD con node_modules de producción" {
            $script:p = New-BuildFixture
            $script:o = New-OutTarball
            Invoke-NodeApiLinuxBuild -ProjectRoot $script:p -Mode source -Entrypoint 'build.js' -OutTarball $script:o 6>$null
            $e = Get-TarEntries $script:o
            $e | Should -Contain 'build.js'
            $e | Should -Contain 'src/main.ts'
            $e | Should -Contain 'node_modules/fake-native/package.json'
            ($e | Where-Object { $_ -like 'node_modules/dev-only*' }) | Should -BeNullOrEmpty
        }
    }
}

Describe "Invoke-NodeApiLinuxBuild — paquetes con binarios de varias plataformas, CRLF y ecosystem" -Skip:(-not $script:hasLinuxBuilder) {

    BeforeAll {
        # La estructura de oracledb 6.10.0 (npm pack): los cinco binarios precompilados en la misma
        # carpeta, con la plataforma en el NOMBRE del archivo. El contenido es una cabecera falsa.
        $script:oracledbLayout = @{
            'build/Release/oracledb-6.10.0-darwin-arm64.node' = 'macho'
            'build/Release/oracledb-6.10.0-darwin-x64.node'   = 'macho'
            'build/Release/oracledb-6.10.0-linux-arm64.node'  = 'elf'
            'build/Release/oracledb-6.10.0-linux-x64.node'    = 'elf'
            'build/Release/oracledb-6.10.0-win32-x64.node'    = 'pe'
        }
    }
    AfterEach {
        if ($script:p) { Remove-Item -Recurse -Force $script:p -ErrorAction SilentlyContinue }
        if ($script:o) { Remove-Item -Force $script:o -ErrorAction SilentlyContinue }
        $script:p = $null; $script:o = $null
    }

    It "build:<Mode>: la estructura de oracledb (plataforma en el nombre del archivo) no bloquea" -ForEach @(
        @{ Mode = 'build'; Entry = 'dist/main.js' }
        @{ Mode = 'source'; Entry = 'build.js' }
    ) {
        $script:p = New-BuildFixture -NativeFiles $script:oracledbLayout
        $script:o = New-OutTarball
        $out = Invoke-NodeApiLinuxBuild -ProjectRoot $script:p -Mode $Mode -Entrypoint $Entry -OutTarball $script:o 6>&1 | Out-String
        Test-Path $script:o | Should -BeTrue
        $out | Should -Match 'Native modules: 2 ELF, 3 prebuilt for other platforms \(ignored\)'
        $e = Get-TarEntries $script:o
        $e | Should -Contain 'node_modules/fake-native/build/Release/oracledb-6.10.0-linux-x64.node'
        $e | Should -Contain 'node_modules/fake-native/build/Release/oracledb-6.10.0-win32-x64.node'
    }

    It "build:<Mode>: un paquete que solo trae binarios de otras plataformas falla, y lo nombra" -ForEach @(
        @{ Mode = 'build'; Entry = 'dist/main.js' }
        @{ Mode = 'source'; Entry = 'build.js' }
    ) {
        $script:p = New-BuildFixture -NativeFiles @{
            'build/Release/oracledb-6.10.0-win32-x64.node'  = 'pe'
            'build/Release/oracledb-6.10.0-darwin-x64.node' = 'macho'
        }
        $script:o = New-OutTarball
        $err = { Invoke-NodeApiLinuxBuild -ProjectRoot $script:p -Mode $Mode -Entrypoint $Entry -OutTarball $script:o 6>$null } |
            Should -Throw -PassThru
        $err.Exception.Message | Should -Match 'node_modules/fake-native'
        $err.Exception.Message | Should -Match 'ELF'
        $err.Exception.Message | Should -Not -Match 'committed'
        Test-Path $script:o | Should -BeFalse
    }

    It "un .node que no es ELF en una ruta que carga Linux: el mensaje no supone que está versionado" {
        $script:p = New-BuildFixture -NativeFiles @{ 'build/Release/addon.node' = 'pe' }
        $script:o = New-OutTarball
        $err = { Invoke-NodeApiLinuxBuild -ProjectRoot $script:p -Mode build -Entrypoint 'dist/main.js' -OutTarball $script:o 6>$null } |
            Should -Throw -PassThru
        $err.Exception.Message | Should -Match 'addon\.node \(PE'
        $err.Exception.Message | Should -Not -Match 'committed'
    }

    It "con core.autocrlf=true, un script de shell del build corre (el árbol sale con LF)" {
        $script:p = New-BuildFixture -AutoCrlf -BuildCommand 'bash scripts/build.sh' -ExtraFiles @{
            'scripts/build.sh' = "set -euo pipefail`nnode build.js`n"
        }
        $script:o = New-OutTarball
        Invoke-NodeApiLinuxBuild -ProjectRoot $script:p -Mode build -Entrypoint 'dist/main.js' -OutTarball $script:o 6>$null
        Get-TarFileText $script:o 'dist/main.js' | Should -Match 'built from the commit'
    }

    It "build:true empaqueta un ecosystem.config.cjs versionado, como build:false" {
        $script:p = New-BuildFixture -ExtraFiles @{ 'ecosystem.config.cjs' = "module.exports = { apps: [] };`n" }
        $script:o = New-OutTarball
        Invoke-NodeApiLinuxBuild -ProjectRoot $script:p -Mode build -Entrypoint 'dist/main.js' -OutTarball $script:o 6>$null
        Get-TarEntries $script:o | Should -Contain 'ecosystem.config.cjs'
    }
}
