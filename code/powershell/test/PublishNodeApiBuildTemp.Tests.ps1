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
# Ahora build:true usa el mismo camino que build:false: un clon superficial de HEAD, con su .git,
# en un directorio temporal de Linux (WSL en Windows), y ahí se instala, se compila y se empaqueta.
# Es un clon y no una copia de los archivos (issue #221): un build que llama a git (git status,
# git archive HEAD, git rev-parse HEAD) tiene que funcionar como en la carpeta del proyecto.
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
                & wsl.exe -d $d -- bash -c 'command -v node >/dev/null && command -v npm >/dev/null && command -v git >/dev/null' 2>$null | Out-Null
                $script:hasLinuxBuilder = ($LASTEXITCODE -eq 0)
            } catch { $script:hasLinuxBuilder = $false }
        }
    } else {
        $script:hasLinuxBuilder = [bool]((Get-Command bash -ErrorAction SilentlyContinue) -and
                                         (Get-Command npm -ErrorAction SilentlyContinue) -and
                                         (Get-Command git -ErrorAction SilentlyContinue))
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

    # Bytes de cabecera de cada formato de binario: un .node falso de cada plataforma.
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
    # puede refrescar el índice, y eso no es parte del proyecto. Con -IncludeGit entra también .git
    # (o el archivo .git de un worktree): para comprobar que el build no escribió nada en el repo.
    function Get-TreeFingerprint([string]$Root, [switch]$IncludeGit) {
        $base = (Resolve-Path -LiteralPath $Root).Path.TrimEnd('\', '/')
        @(Get-ChildItem -LiteralPath $base -Recurse -File -Force |
            Where-Object { $IncludeGit -or $_.FullName.Substring($base.Length) -notmatch '^[\\/]\.git([\\/]|$)' } |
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

    # npm sin packageManager: lo que Resolve-NodeApiPackageManager devuelve para estos proyectos.
    $script:npm = [pscustomobject]@{ Name = 'npm'; Version = ''; Spec = 'npm'; Value = $null; DeclaredIn = $null; ArchiveRoot = '.'; Component = '.'; Error = $null }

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

Describe "Export-GitHeadPack — el commit HEAD, para clonarlo en Linux sin tocar el repositorio (#221)" {
    # Lo que se lleva a Linux: un pack con el commit HEAD (su árbol entero, sin la historia) y la
    # lista de refs (HEAD, su rama y los tags que apuntan a HEAD). El clon superficial se arma allá,
    # con el git de Linux. Aquí solo se lee el repositorio.

    BeforeAll {
        # Objetos de un pack: lo indexa fuera de cualquier repositorio y lo lista.
        function Get-PackObjectIds([string]$Pack) {
            $idx = [IO.Path]::ChangeExtension($Pack, '.idx')
            & git index-pack -o $idx $Pack 2>&1 | Out-Null
            @(& git verify-pack -v $idx | ForEach-Object { if ("$_" -match '^([0-9a-f]{40,64}) ') { $Matches[1] } })
        }
        function Get-Refs([string]$File) { @([IO.File]::ReadAllLines($File) | Where-Object { $_ }) }

        # Una carpeta en otro sistema de archivos que el temporal: otra unidad o WSL en Windows,
        # /dev/shm en Linux. $null si no hay ninguna.
        function Get-OtherFilesystemDir {
            $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
            if ($env:OS -eq 'Windows_NT') {
                $sys = [IO.Path]::GetPathRoot([IO.Path]::GetTempPath())
                foreach ($d in [IO.DriveInfo]::GetDrives()) {
                    if ($d.DriveType -ne 'Fixed' -or -not $d.IsReady -or $d.RootDirectory.FullName -eq $sys) { continue }
                    $p = Join-Path $d.RootDirectory.FullName "i221-xfs-$id"
                    try { New-Item -ItemType Directory -Path $p -ErrorAction Stop | Out-Null; return $p } catch { }
                }
                if ($script:hasWsl) {
                    $p = "\\wsl.localhost\$script:wslDistro\tmp\i221-xfs-$id"
                    try { New-Item -ItemType Directory -Path $p -ErrorAction Stop | Out-Null; return $p } catch { }
                }
                return $null
            }
            if ((Test-Path '/dev/shm') -and ("$(& stat -c %d /dev/shm)" -ne "$(& stat -c %d ([IO.Path]::GetTempPath()))")) {
                $p = "/dev/shm/i221-xfs-$id"
                New-Item -ItemType Directory -Path $p | Out-Null
                return $p
            }
            return $null
        }

        $script:hasWsl = $false
        if ($env:OS -eq 'Windows_NT' -and (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
            try { $script:wslDistro = Get-ValidWSLDistro 6>$null; $script:hasWsl = [bool]$script:wslDistro } catch { }
        }
    }

    BeforeEach {
        # Un monorepo: el componente en code/api, otro componente al lado, dos commits y un tag.
        $script:repo = New-TempDir 'i221-src'
        New-GitRepo $script:repo
        New-Item -ItemType Directory -Path (Join-Path $script:repo 'code/api'), (Join-Path $script:repo 'code/db') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:repo 'README.md') 'root'
        Set-Content -LiteralPath (Join-Path $script:repo 'code/db/schema.sql') 'select 1;'
        Set-Content -LiteralPath (Join-Path $script:repo 'code/api/server.js') 'v1'
        & git -C $script:repo add -A
        & git -C $script:repo commit -q -m one
        $script:parent = "$(& git -C $script:repo rev-parse HEAD)".Trim()
        Set-Content -LiteralPath (Join-Path $script:repo 'code/api/server.js') 'v2'
        & git -C $script:repo add -A
        & git -C $script:repo commit -q -m two
        & git -C $script:repo tag -a v2.0.0 -m 'release 2'
        $script:sha = "$(& git -C $script:repo rev-parse HEAD)".Trim()
        $script:branch = "$(& git -C $script:repo symbolic-ref HEAD)".Trim()
        $script:api = Join-Path $script:repo 'code/api'
        $script:base = Join-Path ([IO.Path]::GetTempPath()) "i221-pack-$([guid]::NewGuid().ToString('N').Substring(0,8))"
    }
    AfterEach {
        Remove-Item -Recurse -Force $script:repo -ErrorAction SilentlyContinue
        Remove-Item -Force "$($script:base).pack", "$($script:base).idx", "$($script:base).refs" -ErrorAction SilentlyContinue
    }

    It "devuelve el sha completo de HEAD, la carpeta del componente y la rama" {
        $r = Export-GitHeadPack -Path $script:api -OutPack "$($script:base).pack" -OutRefs "$($script:base).refs"
        $r.Commit       | Should -Be $script:sha
        $r.ComponentDir | Should -Be 'code/api'
        $r.Branch       | Should -Be $script:branch
        $r.Abbrev       | Should -Be "$(& git -C $script:repo rev-parse --short HEAD)".Trim().Length
    }

    It "Abbrev es el largo del sha corto del proyecto, también con core.abbrev" {
        & git -C $script:repo config core.abbrev 12
        (Export-GitHeadPack -Path $script:api -OutPack "$($script:base).pack" -OutRefs "$($script:base).refs").Abbrev | Should -Be 12
    }

    It "las refs: HEAD primero, su rama y los tags que apuntan a HEAD" {
        Export-GitHeadPack -Path $script:api -OutPack "$($script:base).pack" -OutRefs "$($script:base).refs" | Out-Null
        $refs = Get-Refs "$($script:base).refs"
        $refs[0] | Should -Be "$($script:sha) HEAD"
        $refs | Should -Contain "$($script:sha) $($script:branch)"
        $tagObj = "$(& git -C $script:repo rev-parse refs/tags/v2.0.0)".Trim()
        $refs | Should -Contain "$tagObj refs/tags/v2.0.0"
        [IO.File]::ReadAllText("$($script:base).refs") | Should -Not -Match "`r"
    }

    It "el pack lleva el commit y su árbol entero (también lo de fuera del componente), sin la historia" {
        Export-GitHeadPack -Path $script:api -OutPack "$($script:base).pack" -OutRefs "$($script:base).refs" | Out-Null
        $ids = Get-PackObjectIds "$($script:base).pack"
        $ids | Should -Contain $script:sha
        $ids | Should -Contain "$(& git -C $script:repo rev-parse 'HEAD:code/db/schema.sql')".Trim()
        $ids | Should -Contain "$(& git -C $script:repo rev-parse 'HEAD:code/api/server.js')".Trim()
        $ids | Should -Contain "$(& git -C $script:repo rev-parse refs/tags/v2.0.0)".Trim()
        $ids | Should -Not -Contain $script:parent
        $ids | Should -Not -Contain "$(& git -C $script:repo rev-parse 'HEAD~1:code/api/server.js')".Trim()
    }

    It "lo que no está commiteado no viaja: ni un cambio sin commitear ni un archivo nuevo" {
        Set-Content -LiteralPath (Join-Path $script:api 'server.js') 'uncommitted change'
        Set-Content -LiteralPath (Join-Path $script:api 'untracked.txt') 'untracked file'
        Export-GitHeadPack -Path $script:api -OutPack "$($script:base).pack" -OutRefs "$($script:base).refs" | Out-Null
        $ids = Get-PackObjectIds "$($script:base).pack"
        $ids | Should -Not -Contain "$(& git hash-object (Join-Path $script:api 'server.js'))".Trim()
        $ids | Should -Not -Contain "$(& git hash-object (Join-Path $script:api 'untracked.txt'))".Trim()
    }

    It "solo lee el repositorio: la carpeta y su .git quedan idénticas (objetos, refs, config, índice)" {
        Set-Content -LiteralPath (Join-Path $script:api 'server.js') 'uncommitted change'
        Set-Content -LiteralPath (Join-Path $script:api 'untracked.txt') 'untracked file'
        $before = Get-TreeFingerprint $script:repo -IncludeGit
        $objects = & git -C $script:repo count-objects -v
        $refsBefore = & git -C $script:repo for-each-ref
        Export-GitHeadPack -Path $script:api -OutPack "$($script:base).pack" -OutRefs "$($script:base).refs" | Out-Null
        $after = Get-TreeFingerprint $script:repo -IncludeGit
        ($after -join "`n") | Should -Be ($before -join "`n")
        (& git -C $script:repo count-objects -v) -join "`n" | Should -Be ($objects -join "`n")
        (& git -C $script:repo for-each-ref) -join "`n" | Should -Be ($refsBefore -join "`n")
    }

    It "con .git/objects/pack de solo lectura: arma el pack igual, sin escribir en el .git" {
        # pack-objects con un nombre de base escribe sus temporales en objects/pack del repositorio
        # y después los mueve: falla si esa carpeta no se puede escribir, y deja basura si se corta.
        $packDir = Join-Path $script:repo '.git/objects/pack'
        New-Item -ItemType Directory -Path $packDir -Force | Out-Null
        $before = Get-TreeFingerprint $script:repo -IncludeGit
        $me = $null
        if ($env:OS -eq 'Windows_NT') {
            $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
            & icacls $packDir /deny "${me}:(WD,AD)" | Out-Null
        } elseif ("$(& id -u)" -eq '0') {
            Set-ItResult -Skipped -Because 'root escribe en una carpeta de solo lectura'
            return
        } else {
            & chmod 0555 $packDir
        }
        try {
            $r = Export-GitHeadPack -Path $script:api -OutPack "$($script:base).pack" -OutRefs "$($script:base).refs"
        } finally {
            if ($me) { & icacls $packDir /remove:d $me | Out-Null } else { & chmod 0755 $packDir }
        }
        $r.Commit | Should -Be $script:sha
        Get-PackObjectIds "$($script:base).pack" | Should -Contain $script:sha
        ((Get-TreeFingerprint $script:repo -IncludeGit) -join "`n") | Should -Be ($before -join "`n")
    }

    It "con la salida en otro sistema de archivos: el pack llega entero, y no quedan archivos de más ni en el .git ni allá" {
        $other = Get-OtherFilesystemDir
        if (-not $other) { Set-ItResult -Skipped -Because 'no hay otro sistema de archivos a mano'; return }
        try {
            $before = Get-TreeFingerprint $script:repo -IncludeGit
            $base = Join-Path $other 'src'
            Export-GitHeadPack -Path $script:api -OutPack "$base.pack" -OutRefs "$base.refs" | Out-Null
            @(Get-ChildItem -LiteralPath $other -Force | ForEach-Object Name | Sort-Object) | Should -Be @('src.pack', 'src.refs')
            Copy-Item -LiteralPath "$base.pack" -Destination "$($script:base).pack"
            Get-PackObjectIds "$($script:base).pack" | Should -Contain $script:sha
            ((Get-TreeFingerprint $script:repo -IncludeGit) -join "`n") | Should -Be ($before -join "`n")
        } finally { Remove-Item -Recurse -Force -LiteralPath $other -ErrorAction SilentlyContinue }
    }

    It "deja en la carpeta de salida solo el pack y las refs, que se borran sin -Force" {
        # Los .pack, .idx y .rev que crea git son de solo lectura: un Remove-Item sin -Force no los
        # borra, y con -ErrorAction SilentlyContinue quedaban en el temporal en cada corrida.
        $dir = New-TempDir 'i221-out'
        try {
            Export-GitHeadPack -Path $script:api -OutPack (Join-Path $dir 'src.pack') -OutRefs (Join-Path $dir 'src.refs') | Out-Null
            @(Get-ChildItem -LiteralPath $dir -Force | ForEach-Object Name | Sort-Object) | Should -Be @('src.pack', 'src.refs')
            Remove-Item -LiteralPath (Join-Path $dir 'src.pack'), (Join-Path $dir 'src.refs')
            @(Get-ChildItem -LiteralPath $dir -Force).Count | Should -Be 0
        } finally { Remove-Item -Recurse -Force -LiteralPath $dir -ErrorAction SilentlyContinue }
    }

    It "desde un worktree con HEAD separado: el commit de ese worktree, sin rama" {
        $wt = Join-Path ([IO.Path]::GetTempPath()) "i221-wt-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        try {
            & git -C $script:repo worktree add -q --detach $wt $script:parent 2>$null
            (Get-Item -LiteralPath (Join-Path $wt '.git') -Force).PSIsContainer | Should -BeFalse
            $before = Get-TreeFingerprint $script:repo -IncludeGit
            $wtBefore = Get-TreeFingerprint $wt -IncludeGit
            $r = Export-GitHeadPack -Path (Join-Path $wt 'code/api') -OutPack "$($script:base).pack" -OutRefs "$($script:base).refs"
            $r.Commit       | Should -Be $script:parent
            $r.ComponentDir | Should -Be 'code/api'
            $r.Branch       | Should -BeNullOrEmpty
            Get-Refs "$($script:base).refs" | Should -Be @("$($script:parent) HEAD")
            Get-PackObjectIds "$($script:base).pack" | Should -Contain $script:parent
            ((Get-TreeFingerprint $script:repo -IncludeGit) -join "`n") | Should -Be ($before -join "`n")
            ((Get-TreeFingerprint $wt -IncludeGit) -join "`n") | Should -Be ($wtBefore -join "`n")
        } finally {
            & git -C $script:repo worktree remove --force $wt 2>$null
            Remove-Item -Recurse -Force $wt -ErrorAction SilentlyContinue
        }
    }

    It "sin repositorio git: falla con un mensaje claro" {
        $noGit = New-TempDir 'i221-nogit'
        try {
            { Export-GitHeadPack -Path $noGit -OutPack "$($script:base).pack" -OutRefs "$($script:base).refs" } |
                Should -Throw -ExpectedMessage '*repositorio git*'
        } finally { Remove-Item -Recurse -Force $noGit -ErrorAction SilentlyContinue }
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
        $steps = Get-NodeApiBuildPlanSteps -Build $true -Commit 'abc1234' -Location 'WSL (Ubuntu)' -Entrypoint 'dist/main.js' -PackageManager $script:npm
        $all = $steps -join "`n"
        $all | Should -Match 'abc1234'
        # Un clon de git de HEAD, no una copia de los archivos (#221): el build puede llamar a git.
        $all | Should -Match 'clon superficial'
        $all | Should -Match 'con su \.git'
        $all | Should -Not -Match 'git archive de HEAD'
        $all | Should -Match 'WSL \(Ubuntu\)'
        $all | Should -Match 'npm ci'
        $all | Should -Match 'npm run build'
        $all | Should -Match 'npm ci --omit=dev'
        $all | Should -Match 'carpeta del proyecto no se toca'
        $all | Should -Match 'dist/main\.js'
        $all | Should -Not -Match 'ELF'
    }

    It "build:false: también dice el commit y dónde se instala" {
        $all = (Get-NodeApiBuildPlanSteps -Build $false -Commit 'abc1234' -Location 'WSL (Ubuntu)' -Entrypoint 'server.js' -PackageManager $script:npm) -join "`n"
        $all | Should -Match 'abc1234'
        $all | Should -Match 'clon superficial'
        $all | Should -Match 'sin su \.git'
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
                $script:buildOutput = Invoke-NodeApiLinuxBuild -PackageManager (Resolve-NodeApiPackageManager -ProjectRoot $script:proj) -Mode build `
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

        It "el .node empaquetado sale del build en Linux, no de la carpeta local" {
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

        It "los .node no se inspeccionan: los de otras plataformas se empaquetan tal cual (ADR 0031)" {
            $script:p = New-BuildFixture -NativeFiles @{
                'build/Release/addon.node'                     = 'pe'
                'prebuilds/darwin-x64+arm64/node.napi.node'    = 'macho'
                'build/Release/oracledb-6.10.0-win32-x64.node' = 'pe'
            }
            $script:o = New-OutTarball
            $out = Invoke-NodeApiLinuxBuild -PackageManager (Resolve-NodeApiPackageManager -ProjectRoot $script:p) -Mode build -Entrypoint 'dist/main.js' -OutTarball $script:o 6>&1 | Out-String
            $out | Should -Not -Match 'ELF|Native modules'
            $e = Get-TarEntries $script:o
            $e | Should -Contain 'node_modules/fake-native/build/Release/addon.node'
            $e | Should -Contain 'node_modules/fake-native/build/Release/oracledb-6.10.0-win32-x64.node'
        }

        It "un build que no produce el entrypoint falla con un mensaje claro, y no deja tarball" {
            $script:p = New-BuildFixture -BuildWrites 'out/index.js'
            $script:o = New-OutTarball
            { Invoke-NodeApiLinuxBuild -PackageManager (Resolve-NodeApiPackageManager -ProjectRoot $script:p) -Mode build -Entrypoint 'dist/main.js' -OutTarball $script:o 6>$null } |
                Should -Throw -ExpectedMessage "*entrypoint 'dist/main.js'*"
            Test-Path $script:o | Should -BeFalse
        }

        It "build:false sigue empaquetando el fuente de HEAD con node_modules de producción" {
            $script:p = New-BuildFixture
            $script:o = New-OutTarball
            Invoke-NodeApiLinuxBuild -PackageManager (Resolve-NodeApiPackageManager -ProjectRoot $script:p) -Mode source -Entrypoint 'build.js' -OutTarball $script:o 6>$null
            $e = Get-TarEntries $script:o
            $e | Should -Contain 'build.js'
            $e | Should -Contain 'src/main.ts'
            $e | Should -Contain 'node_modules/fake-native/package.json'
            ($e | Where-Object { $_ -like 'node_modules/dev-only*' }) | Should -BeNullOrEmpty
        }
    }
}

Describe "Invoke-NodeApiLinuxBuild — CRLF y ecosystem" -Skip:(-not $script:hasLinuxBuilder) {

    AfterEach {
        if ($script:p) { Remove-Item -Recurse -Force $script:p -ErrorAction SilentlyContinue }
        if ($script:o) { Remove-Item -Force $script:o -ErrorAction SilentlyContinue }
        $script:p = $null; $script:o = $null
    }

    It "con core.autocrlf=true, un script de shell del build corre (el árbol sale con LF)" {
        $script:p = New-BuildFixture -AutoCrlf -BuildCommand 'bash scripts/build.sh' -ExtraFiles @{
            'scripts/build.sh' = "set -euo pipefail`nnode build.js`n"
        }
        $script:o = New-OutTarball
        Invoke-NodeApiLinuxBuild -PackageManager (Resolve-NodeApiPackageManager -ProjectRoot $script:p) -Mode build -Entrypoint 'dist/main.js' -OutTarball $script:o 6>$null
        Get-TarFileText $script:o 'dist/main.js' | Should -Match 'built from the commit'
    }

    It "build:true empaqueta un ecosystem.config.cjs versionado, como build:false" {
        $script:p = New-BuildFixture -ExtraFiles @{ 'ecosystem.config.cjs' = "module.exports = { apps: [] };`n" }
        $script:o = New-OutTarball
        Invoke-NodeApiLinuxBuild -PackageManager (Resolve-NodeApiPackageManager -ProjectRoot $script:p) -Mode build -Entrypoint 'dist/main.js' -OutTarball $script:o 6>$null
        Get-TarEntries $script:o | Should -Contain 'ecosystem.config.cjs'
    }
}

Describe "Invoke-NodeApiLinuxBuild — un build que llama a git, en un componente de un monorepo (#221)" -Skip:(-not $script:hasLinuxBuilder) {
    # El caso del issue: un script de empaquetado para una API sin compilación que exige el árbol
    # limpio (git status --porcelain), copia el árbol commiteado con git archive HEAD -- . a dist/
    # y registra git rev-parse --short HEAD. Con la copia por git archive no había .git y el build
    # fallaba; en el clon superficial de HEAD tiene que funcionar como en la carpeta del proyecto.

    BeforeAll {
        # Un monorepo: la API en code/api, otro componente al lado; el build usa git.
        function New-GitBuildMonorepo([string]$Component = 'code/api', [hashtable]$ExtraFiles = @{}) {
            $root = New-TempDir 'i221-mono'
            $api = Join-Path $root $Component
            New-Item -ItemType Directory -Path (Join-Path $api 'src'), (Join-Path $api 'scripts'), (Join-Path $root 'code/db') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $root 'README.md') 'monorepo'
            Set-Content -LiteralPath (Join-Path $root 'code/db/schema.sql') 'select 1;'
            New-Item -ItemType Directory -Path (Join-Path $api 'vendor') -Force | Out-Null
            New-VendorPackage -Dest (Join-Path $api 'vendor') -Name 'prod-dep' -Files @{}
            Set-Content -LiteralPath (Join-Path $api 'package.json') (@(
                '{'
                '  "name": "demo-git-build", "version": "3.1.0",'
                '  "scripts": { "build": "node scripts/build.js" },'
                '  "dependencies": { "prod-dep": "file:vendor/prod-dep-1.0.0.tgz" }'
                '}'
            ) -join "`n")
            Set-Content -LiteralPath (Join-Path $api '.gitignore') @('node_modules/', 'dist/')
            Set-Content -LiteralPath (Join-Path $api 'src/app.js') 'module.exports = "committed";'
            [IO.File]::WriteAllText((Join-Path $api 'scripts/build.js'), @'
const { execSync } = require("child_process");
const fs = require("fs");
const git = (args) => execSync("git " + args, { encoding: "utf8" }).trim();
const dirty = git("status --porcelain") + git("status --porcelain --untracked-files=no -- .");
if (dirty) { console.error("dirty work tree:\n" + dirty); process.exit(1); }
fs.rmSync("dist", { recursive: true, force: true });
fs.mkdirSync("dist/app", { recursive: true });
execSync("git archive --format=tar HEAD -- . | tar -x -C dist/app");
fs.writeFileSync("dist/commit.txt", git("rev-parse --short HEAD") + "\n" + git("rev-parse HEAD") + "\n");
fs.writeFileSync("dist/branch.txt", git("rev-parse --abbrev-ref HEAD") + "\n");
fs.writeFileSync("dist/describe.txt", git("describe --tags --always") + "\n");
fs.writeFileSync("dist/main.js", "module.exports = 1;\n");
console.log("packaged " + git("rev-parse --short HEAD"));
'@.Replace("`r`n", "`n"))
            Push-Location $api
            try { & npm install --package-lock-only --ignore-scripts --no-audit --no-fund --offline 2>&1 | Out-Null }
            finally { Pop-Location }
            if (-not (Test-Path (Join-Path $api 'package-lock.json'))) { throw 'No se generó package-lock.json.' }
            foreach ($rel in $ExtraFiles.Keys) { [IO.File]::WriteAllText((Join-Path $api $rel), $ExtraFiles[$rel]) }
            New-GitRepo $root
            # Un repositorio grande abrevia el sha a más de 7 caracteres; el clon tiene que dar el mismo.
            & git -C $root config core.abbrev 11
            & git -C $root add -A 2>$null
            & git -C $root commit -q -m one
            Set-Content -LiteralPath (Join-Path $api 'src/app.js') 'module.exports = "committed v2";'
            & git -C $root add -A 2>$null
            & git -C $root commit -q -m two
            & git -C $root tag -a v3.1.0 -m 'release 3.1.0'
            return $root
        }

        # Lo que el build vería si leyera la carpeta: un cambio sin commitear y archivos nuevos.
        function Add-UncommittedWork([string]$Api) {
            Set-Content -LiteralPath (Join-Path $Api 'src/app.js') 'module.exports = "UNCOMMITTED";'
            Set-Content -LiteralPath (Join-Path $Api 'untracked.txt') 'untracked file'
            Set-Content -LiteralPath (Join-Path $Api 'src/untracked.js') 'untracked file'
        }

        # El estado del repositorio que el build no tiene que cambiar.
        function Get-RepoState([string]$Root) {
            [pscustomobject]@{
                Files   = (Get-TreeFingerprint $Root -IncludeGit) -join "`n"
                Objects = (& git -C $Root count-objects -v 2>$null) -join "`n"
                Refs    = (& git -C $Root for-each-ref) -join "`n"
                Status  = (& git -C $Root status --porcelain) -join "`n"
                Config  = (Get-FileHash -LiteralPath (Join-Path "$(& git -C $Root rev-parse --path-format=absolute --git-common-dir)".Trim() 'config')).Hash
            }
        }

        # Lo que el armado deja en el temporal del equipo: el pack, las refs y el script se borran.
        function Get-PsdevopsTemp {
            @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'psdevops_*' -File -Force | ForEach-Object Name | Sort-Object)
        }

        function Test-BuildDirGone([string]$Output) {
            if ($Output -notmatch 'Build dir: (/\S+)') { throw "La salida no dice el directorio del build:`n$Output" }
            $dir = $Matches[1]
            if ($env:OS -eq 'Windows_NT') {
                & wsl.exe -d (Get-ValidWSLDistro 6>$null) -- test -e $dir
                return ($LASTEXITCODE -ne 0)
            }
            return (-not (Test-Path -LiteralPath $dir))
        }
    }

    Context "desde la carpeta del componente, en una rama, con trabajo sin commitear" {
        BeforeAll {
            $script:mono = New-GitBuildMonorepo
            $script:api = Join-Path $script:mono 'code/api'
            Add-UncommittedWork $script:api
            $script:short = "$(& git -C $script:mono rev-parse --short HEAD)".Trim()
            $script:full = "$(& git -C $script:mono rev-parse HEAD)".Trim()
            $script:branchName = "$(& git -C $script:mono rev-parse --abbrev-ref HEAD)".Trim()
            $script:stateBefore = Get-RepoState $script:mono
            $script:out = New-OutTarball
            $script:tempBefore = Get-PsdevopsTemp
            $script:buildOutput = Invoke-NodeApiLinuxBuild -PackageManager (Resolve-NodeApiPackageManager -ProjectRoot $script:api) -Mode build `
                -Entrypoint 'dist/main.js' -OutTarball $script:out 6>&1 | Out-String
            $script:tempAfter = Get-PsdevopsTemp
            $script:stateAfter = Get-RepoState $script:mono
            $script:entries = Get-TarEntries $script:out
        }
        AfterAll {
            Remove-Item -Recurse -Force $script:mono -ErrorAction SilentlyContinue
            Remove-Item -Force $script:out -ErrorAction SilentlyContinue
        }

        It "el build corre: git status limpio, git archive y git rev-parse funcionan" {
            $script:buildOutput | Should -Match "packaged $($script:short)"
            $script:entries | Should -Contain 'dist/main.js'
        }

        It "git rev-parse HEAD en el build es el HEAD del proyecto (el sha real)" {
            Get-TarFileText $script:out 'dist/commit.txt' | Should -Be "$($script:short)`n$($script:full)`n"
        }

        It "la rama y los tags de HEAD: rev-parse --abbrev-ref y git describe como en el proyecto" {
            Get-TarFileText $script:out 'dist/branch.txt' | Should -Be "$($script:branchName)`n"
            Get-TarFileText $script:out 'dist/describe.txt' | Should -Be "v3.1.0`n"
        }

        It "git archive HEAD -- . en el componente da el componente, con el contenido commiteado" {
            Get-TarFileText $script:out 'dist/app/src/app.js' | Should -Match 'committed v2'
            $script:entries | Should -Contain 'dist/app/package.json'
            ($script:entries | Where-Object { $_ -match 'schema\.sql|README\.md' }) | Should -BeNullOrEmpty
        }

        It "lo que no está commiteado no llega al artefacto" {
            ($script:entries | Where-Object { $_ -match 'untracked' }) | Should -BeNullOrEmpty
            Get-TarFileText $script:out 'dist/app/src/app.js' | Should -Not -Match 'UNCOMMITTED'
        }

        It "el .git del clon no viaja en el artefacto" {
            ($script:entries | Where-Object { $_ -match '(^|/)\.git(/|$)' }) | Should -BeNullOrEmpty
        }

        It "la carpeta del proyecto y su .git quedan idénticos: archivos, objetos, refs, estado, config" {
            $script:stateAfter.Files   | Should -Be $script:stateBefore.Files
            $script:stateAfter.Objects | Should -Be $script:stateBefore.Objects
            $script:stateAfter.Refs    | Should -Be $script:stateBefore.Refs
            $script:stateAfter.Status  | Should -Be $script:stateBefore.Status
            $script:stateAfter.Config  | Should -Be $script:stateBefore.Config
        }

        It "el directorio temporal del build se borra al terminar" {
            Test-BuildDirGone $script:buildOutput | Should -BeTrue
        }

        It "en el temporal del equipo no queda nada: ni el pack, ni las refs, ni el script" {
            @($script:tempAfter | Where-Object { $script:tempBefore -notcontains $_ }) | Should -BeNullOrEmpty
        }
    }

    Context "build:false en un componente con espacios, comillas y `$ en la ruta, y un archivo eol=crlf" {
        # El paquete de build:false es el fuente como lo daba git archive del componente: con los
        # fines de línea de .gitattributes (eol=crlf da CRLF). La ruta del componente llega intacta
        # a Linux, sin que un shell la vuelva a interpretar.
        BeforeAll {
            $script:comp = "code/it's `$HOME api"
            $script:mono = New-GitBuildMonorepo -Component $script:comp -ExtraFiles @{
                '.gitattributes' = "*.cmd text eol=crlf`n"
                'run.cmd'        = "@echo off`necho run`n"
            }
            $script:api = Join-Path $script:mono $script:comp
            $script:stateBefore = Get-RepoState $script:mono
            $script:out = New-OutTarball
            $script:buildOutput = Invoke-NodeApiLinuxBuild -PackageManager (Resolve-NodeApiPackageManager -ProjectRoot $script:api) -Mode source `
                -Entrypoint 'src/app.js' -OutTarball $script:out 6>&1 | Out-String
            $script:entries = Get-TarEntries $script:out
        }
        AfterAll {
            Remove-Item -Recurse -Force $script:mono -ErrorAction SilentlyContinue
            Remove-Item -Force $script:out -ErrorAction SilentlyContinue
        }

        It "empaqueta el fuente del componente, con node_modules y sin el .git" {
            Get-TarFileText $script:out 'src/app.js' | Should -Match 'committed v2'
            $script:entries | Should -Contain 'node_modules/prod-dep/package.json'
            ($script:entries | Where-Object { $_ -match '(^|/)\.git(/|$)|schema\.sql|README\.md' }) | Should -BeNullOrEmpty
        }

        It "un archivo eol=crlf sale con CRLF, como en el checkout y en git archive del componente" {
            Get-TarFileText $script:out 'run.cmd' | Should -BeExactly "@echo off`r`necho run`r`n"
        }

        It "el repositorio queda idéntico" {
            $now = Get-RepoState $script:mono
            foreach ($k in 'Files', 'Objects', 'Refs', 'Status', 'Config') { $now.$k | Should -Be $script:stateBefore.$k }
        }
    }

    Context "desde un worktree con HEAD separado" {
        BeforeAll {
            $script:mono = New-GitBuildMonorepo
            $script:wt = Join-Path ([IO.Path]::GetTempPath()) "i221-wt-$([guid]::NewGuid().ToString('N').Substring(0,8))"
            & git -C $script:mono worktree add -q --detach $script:wt 'HEAD~1' 2>$null
            $script:full = "$(& git -C $script:wt rev-parse HEAD)".Trim()
            $script:short = "$(& git -C $script:wt rev-parse --short HEAD)".Trim()
            $script:stateBefore = Get-RepoState $script:mono
            $script:wtBefore = Get-RepoState $script:wt
            $script:out = New-OutTarball
            $script:buildOutput = Invoke-NodeApiLinuxBuild -PackageManager (Resolve-NodeApiPackageManager -ProjectRoot (Join-Path $script:wt 'code/api')) -Mode build `
                -Entrypoint 'dist/main.js' -OutTarball $script:out 6>&1 | Out-String
        }
        AfterAll {
            & git -C $script:mono worktree remove --force $script:wt 2>$null
            Remove-Item -Recurse -Force $script:wt, $script:mono -ErrorAction SilentlyContinue
            Remove-Item -Force $script:out -ErrorAction SilentlyContinue
        }

        It "compila el commit del worktree, con HEAD separado como en el proyecto" {
            Get-TarFileText $script:out 'dist/commit.txt' | Should -Be "$($script:short)`n$($script:full)`n"
            Get-TarFileText $script:out 'dist/branch.txt' | Should -Be "HEAD`n"
            Get-TarFileText $script:out 'dist/app/src/app.js' | Should -Match '"committed"'
        }

        It "sin tags en ese commit, git describe --always da el sha (el clon no tiene la historia)" {
            Get-TarFileText $script:out 'dist/describe.txt' | Should -Be "$($script:short)`n"
        }

        It "ni el worktree ni el repositorio principal cambian" {
            $now = Get-RepoState $script:mono
            $wtNow = Get-RepoState $script:wt
            foreach ($k in 'Files', 'Objects', 'Refs', 'Status', 'Config') {
                $now.$k   | Should -Be $script:stateBefore.$k
                $wtNow.$k | Should -Be $script:wtBefore.$k
            }
        }

        It "el directorio temporal del build se borra al terminar" {
            Test-BuildDirGone $script:buildOutput | Should -BeTrue
        }
    }

    Context "build:false en la raíz del repositorio" {
        It "empaqueta el fuente de HEAD sin el .git del clon" {
            $p = New-BuildFixture
            $o = New-OutTarball
            try {
                Invoke-NodeApiLinuxBuild -PackageManager (Resolve-NodeApiPackageManager -ProjectRoot $p) -Mode source -Entrypoint 'build.js' -OutTarball $o 6>$null
                $e = Get-TarEntries $o
                $e | Should -Contain 'build.js'
                ($e | Where-Object { $_ -match '(^|/)\.git(/|$)' }) | Should -BeNullOrEmpty
            } finally {
                Remove-Item -Recurse -Force $p -ErrorAction SilentlyContinue
                Remove-Item -Force $o -ErrorAction SilentlyContinue
            }
        }
    }

    Context "si el build falla" {
        It "el directorio temporal se borra igual y no queda tarball" {
            $mono = New-GitBuildMonorepo
            $o = New-OutTarball
            try {
                $err = $null
                $tempBefore = Get-PsdevopsTemp
                try {
                    Invoke-NodeApiLinuxBuild -PackageManager (Resolve-NodeApiPackageManager -ProjectRoot (Join-Path $mono 'code/api')) -Mode build -Entrypoint 'dist/other.js' `
                        -OutTarball $o -InformationVariable iv 6>$null
                } catch { $err = $_.Exception.Message }
                $err | Should -Match "entrypoint 'dist/other.js'"
                Test-Path $o | Should -BeFalse
                Test-BuildDirGone ($iv | Out-String) | Should -BeTrue
                @(Get-PsdevopsTemp | Where-Object { $tempBefore -notcontains $_ }) | Should -BeNullOrEmpty
            } finally {
                Remove-Item -Recurse -Force $mono -ErrorAction SilentlyContinue
                Remove-Item -Force $o -ErrorAction SilentlyContinue
            }
        }
    }
}
