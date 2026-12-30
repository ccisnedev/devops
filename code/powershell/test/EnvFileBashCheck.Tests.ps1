# EnvFileBashCheck.Tests.ps1
# Issue #151: un valor con espacios sin comillas en el env file tumbaba la app en pm2.
#
# Sin ecosystem (Publish-DartApi, o Publish-NodeApi sin runtime.env/runtime.processes),
# Manage-NodeProcess.sh carga el .env con bash ('set -a; . .env') para pasárselo a pm2. Una
# línea como
#
#   MSSQL_DRIVER=ODBC Driver 17 for SQL Server
#
# es válida para dotenv y para package:dotenv, pero bash la lee como 'MSSQL_DRIVER=ODBC' seguido
# del comando 'Driver': 127, y con 'set -e' el script terminaba DESPUÉS de 'pm2 delete', con la
# app ya borrada de pm2 y 'current' apuntando al release nuevo. -Plan no lo veía y 'bash -n' no
# sirve: la línea es sintácticamente un comando.
#
# Ahora el env file se revisa en local antes de subir nada (-Plan lo muestra, -Apply y
# -PushShared se niegan), y el script prueba la carga antes de tocar el proceso que corre.
# Los mensajes dicen línea y clave, nunca el valor: es un secreto.

BeforeDiscovery {
    # El oráculo: el bash real. Git Bash en Windows (no el bash.exe de WSL, que traduce rutas de
    # otra forma), /bin/bash en Linux y macOS.
    $script:BashPath = $null
    if ($IsWindows -or $env:OS -eq 'Windows_NT') {
        $candidato = Join-Path $env:ProgramFiles 'Git\bin\bash.exe'
        if (Test-Path -LiteralPath $candidato) { $script:BashPath = $candidato }
    } elseif (Test-Path '/bin/bash') {
        $script:BashPath = '/bin/bash'
    }
}

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"
    . "$PSScriptRoot/../Private/EnvFileBashCheck.ps1"

    $script:BashPath = $null
    if ($IsWindows -or $env:OS -eq 'Windows_NT') {
        $candidato = Join-Path $env:ProgramFiles 'Git\bin\bash.exe'
        if (Test-Path -LiteralPath $candidato) { $script:BashPath = $candidato }
    } elseif (Test-Path '/bin/bash') {
        $script:BashPath = '/bin/bash'
    }

    function P([string[]]$Lines) { @(Get-EnvFileBashProblem -Lines $Lines) }

    function New-EnvFixture([string[]]$Lines) {
        $dir = Join-Path ([IO.Path]::GetTempPath()) "envbash_$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $path = Join-Path $dir '.env.production'
        [IO.File]::WriteAllText($path, (($Lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
        return [pscustomobject]@{ Dir = $dir; Path = $path }
    }
}

Describe "Get-EnvFileBashProblem — lo que bash sí carga como asignación" {

    It "no marca nada en '<Linea>'" -ForEach @(
        @{ Linea = '' }
        @{ Linea = '   ' }
        @{ Linea = '# comentario con espacios y $(cosas)' }
        @{ Linea = '   # comentario con sangría' }
        @{ Linea = 'PORT=8080' }
        @{ Linea = 'export NODE_ENV=production' }
        @{ Linea = 'EMPTY=' }
        @{ Linea = "MSSQL_DRIVER='ODBC Driver 17 for SQL Server'" }
        @{ Linea = 'GREETING="hello world"' }
        @{ Linea = 'KEY=value # comentario al final' }
        @{ Linea = 'KEY=value   ' }
        @{ Linea = 'URL=https://example.com/a?b=1' }
        @{ Linea = "PASSWORD='pa`$word with `$(nothing) and ``ticks``'" }
        @{ Linea = '_UNDERSCORE_1=x' }
        @{ Linea = 'export NODE_OPTIONS' }
    ) {
        P @($Linea) | Should -BeNullOrEmpty
    }

    It "un valor entre comillas puede ocupar varias líneas (una llave PEM)" {
        # bash y dotenv lo aceptan; marcarlo como comilla sin cerrar sería un falso positivo.
        $r = P @('PEM="-----BEGIN KEY-----', 'abc def', '-----END KEY-----"', "SINGLE='a", "b'", 'PORT=1')
        $r | Should -BeNullOrEmpty
    }

    It "las claves MACSS_DEPLOY_* no se revisan si se dejan en blanco (no viajan al servidor)" {
        # El helper que lee el archivo las reemplaza por líneas vacías: así no se revisa lo que no
        # se sube, y los números de línea siguen siendo los del archivo del usuario.
        P @('', 'PORT=1') | Should -BeNullOrEmpty
    }
}

Describe "Get-EnvFileBashProblem — lo que bash no carga como asignación (error)" {

    It "el caso del issue: espacios sin comillas" {
        $r = P @('PORT=8080', 'MSSQL_DRIVER=ODBC Driver 17 for SQL Server')
        $r.Count | Should -Be 1
        $r[0].Level | Should -Be 'error'
        $r[0].Line | Should -Be 2
        $r[0].Key | Should -Be 'MSSQL_DRIVER'
        $r[0].Reason | Should -Match 'espacio'
    }

    It "'<Linea>' es un error en la clave '<Clave>'" -ForEach @(
        @{ Linea = 'KEY = value';          Clave = 'KEY';    Motivo = "alrededor del '='" }
        @{ Linea = 'KEY =value';           Clave = 'KEY';    Motivo = "alrededor del '='" }
        @{ Linea = 'KEY= value';           Clave = 'KEY';    Motivo = 'espacio' }
        @{ Linea = 'MY-KEY=1';             Clave = '';       Motivo = 'nombre' }
        @{ Linea = 'my.key=1';             Clave = '';       Motivo = 'nombre' }
        @{ Linea = '1KEY=1';               Clave = '';       Motivo = 'nombre' }
        @{ Linea = 'CLAVE_AÑO=1';          Clave = '';       Motivo = 'nombre' }
        @{ Linea = "$([char]0x212A)EY=1";  Clave = '';       Motivo = 'nombre' }
        @{ Linea = 'EXPORT KEY=v';         Clave = '';       Motivo = 'no es una asignación' }
        @{ Linea = 'Export KEY=v';         Clave = '';       Motivo = 'no es una asignación' }
        @{ Linea = 'UID=1000';             Clave = 'UID';    Motivo = 'solo lectura' }
        @{ Linea = 'EUID=1000';            Clave = 'EUID';   Motivo = 'solo lectura' }
        @{ Linea = 'PPID=1';               Clave = 'PPID';   Motivo = 'solo lectura' }
        @{ Linea = 'SHELLOPTS=x';          Clave = 'SHELLOPTS'; Motivo = 'solo lectura' }
        @{ Linea = 'BASHOPTS=x';           Clave = 'BASHOPTS'; Motivo = 'solo lectura' }
        @{ Linea = 'export BASH_VERSINFO=x'; Clave = 'BASH_VERSINFO'; Motivo = 'solo lectura' }
        @{ Linea = 'KEY=${MISSING:?msg}';  Clave = 'KEY';    Motivo = 'corta la carga' }
        @{ Linea = 'KEY="${MISSING?}"';    Clave = 'KEY';    Motivo = 'corta la carga' }
        @{ Linea = 'KEY=${}';              Clave = 'KEY';    Motivo = 'no puede evaluar' }
        @{ Linea = 'KEY=${abc';            Clave = 'KEY';    Motivo = 'no puede evaluar' }
        @{ Linea = 'KEY="${abc"';          Clave = 'KEY';    Motivo = 'no puede evaluar' }
        @{ Linea = 'KEY=${a b}';           Clave = 'KEY';    Motivo = 'no puede evaluar' }
        @{ Linea = 'KEY=${a.b}';           Clave = 'KEY';    Motivo = 'no puede evaluar' }
        @{ Linea = 'KEY=${a*}';            Clave = 'KEY';    Motivo = 'no puede evaluar' }
        @{ Linea = 'KEY=${!a}';            Clave = 'KEY';    Motivo = 'no puede evaluar' }
        @{ Linea = 'KEY=${a:-${b c}}';     Clave = 'KEY';    Motivo = 'no puede evaluar' }
        @{ Linea = "KEY=`$'abc";           Clave = 'KEY';    Motivo = 'comilla simple' }
        @{ Linea = "KEY='sin cerrar";      Clave = 'KEY';    Motivo = 'comilla simple' }
        @{ Linea = 'KEY="sin cerrar';      Clave = 'KEY';    Motivo = 'comilla doble' }
        @{ Linea = 'KEY=$(whoami)';        Clave = 'KEY';    Motivo = 'sustitución' }
        @{ Linea = 'KEY="x$(whoami)"';     Clave = 'KEY';    Motivo = 'sustitución' }
        @{ Linea = 'KEY=`whoami`';         Clave = 'KEY';    Motivo = 'sustitución' }
        @{ Linea = 'KEY="`whoami`"';       Clave = 'KEY';    Motivo = 'sustitución' }
        @{ Linea = 'URL=https://example.com/?a=1&b=2'; Clave = 'URL'; Motivo = 'operador' }
        @{ Linea = 'KEY=a;b';              Clave = 'KEY';    Motivo = 'operador' }
        @{ Linea = 'KEY=a|b';              Clave = 'KEY';    Motivo = 'operador' }
        @{ Linea = 'KEY=a>b';              Clave = 'KEY';    Motivo = 'operador' }
        @{ Linea = 'KEY=(a)';              Clave = 'KEY';    Motivo = 'operador' }
        @{ Linea = 'KEY=abc\';             Clave = 'KEY';    Motivo = 'línea siguiente' }
        @{ Linea = 'export KEY=two words'; Clave = 'KEY';    Motivo = 'espacio' }
    ) {
        $r = P @($Linea)
        $r.Count | Should -Be 1
        $r[0].Level | Should -Be 'error'
        $r[0].Line | Should -Be 1
        "$($r[0].Key)" | Should -BeExactly $Clave
        $r[0].Reason | Should -Match $Motivo
    }

    It "un nombre de clave inválido no se muestra: puede ser parte de un secreto pegado" {
        # Una llave PEM o un token sin comillas deja líneas como 'xxxx==' o 'eyJ...=...'.
        foreach ($linea in '9fK2xLmN0pQzR7tYw==', 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.abc-def=', 'sk-live.9fK2xLmN0pQ=abc') {
            $r = P @($linea)
            $r.Count | Should -Be 1
            $r[0].Level | Should -Be 'error'
            $r[0].Key | Should -BeNullOrEmpty
        }
    }

    It "una línea que no es una asignación no tiene clave que mostrar" {
        # Podría ser un secreto pegado sin clave: no se repite.
        $r = P @('PORT=1', 'unSecretoPegadoSinClave')
        $r.Count | Should -Be 1
        $r[0].Line | Should -Be 2
        $r[0].Key | Should -BeNullOrEmpty
        $r[0].Reason | Should -Match 'no es una asignación'
    }

    It "cuenta las líneas de un valor de varias líneas" {
        $r = P @('PEM="a', 'b', 'c"', 'BAD=x y')
        $r.Count | Should -Be 1
        $r[0].Line | Should -Be 4
        $r[0].Key | Should -Be 'BAD'
    }

    It "una comilla sin cerrar se informa en la línea donde se abre" {
        $r = P @('PORT=1', "KEY='abc", 'OTHER=1')
        $r.Count | Should -Be 1
        $r[0].Line | Should -Be 2
        $r[0].Key | Should -Be 'KEY'
    }

    It "informa todas las líneas con problemas, en orden" {
        $r = P @('A=one two', 'B=ok', 'C=three four', 'D=$(x)')
        @($r.Line) | Should -Be @(1, 3, 4)
        @($r.Key) | Should -Be @('A', 'C', 'D')
    }

    It "acepta líneas con CRLF como si fueran LF" {
        P @("PORT=8080`r", "KEY='a b'`r") | Should -BeNullOrEmpty
    }
}

Describe "Get-EnvFileBashProblem — lo que bash carga con otro valor (aviso)" {

    It "'<Linea>' avisa: <Motivo>" -ForEach @(
        @{ Linea = 'DB_PASS=pa$word';           Motivo = "'\$'" }
        @{ Linea = 'URL="http://${HOST}/x"';    Motivo = "'\$'" }
        @{ Linea = 'JSON={"a":1}';              Motivo = 'comillas dentro' }
        @{ Linea = "MIX=abc'def'";              Motivo = 'comillas dentro' }
        @{ Linea = 'WIN=C:\tmp';                Motivo = 'barra invertida' }
        @{ Linea = 'DIR=~/data';                Motivo = 'carpeta del usuario' }
        @{ Linea = 'PATHS=/a:~/b';              Motivo = 'carpeta del usuario' }
        @{ Linea = 'N=$[1+1]';                  Motivo = "'\$'" }
        @{ Linea = "Q=`$'it\'s'";               Motivo = "'\$'" }
        @{ Linea = 'KEY=${a-b c}';              Motivo = "'\$'" }
        @{ Linea = 'KEY="${a-b c}x"';           Motivo = "'\$'" }
        @{ Linea = 'KEY=${#a}';                 Motivo = "'\$'" }
        @{ Linea = 'KEY=${a:0:1}';              Motivo = "'\$'" }
        @{ Linea = 'KEY=${!a*}';                Motivo = "'\$'" }
        @{ Linea = 'KEY=${a:-${b}}';            Motivo = "'\$'" }
        @{ Linea = 'PATH+=:/opt/bin';           Motivo = 'añade' }
    ) {
        $r = P @($Linea)
        $r.Count | Should -Be 1
        $r[0].Level | Should -Be 'warn'
        $r[0].Reason | Should -Match $Motivo
    }

    It "un error manda sobre un aviso en la misma línea" {
        $r = P @('KEY=$HOME and more')
        $r.Count | Should -Be 1
        $r[0].Level | Should -Be 'error'
    }
}

Describe "Get-EnvFileBashProblem — nunca muestra valores" {

    It "ni el motivo ni el texto formateado repiten el valor" {
        $lineas = @(
            'SECRET=hunter2 swordfish',
            'PASS=$(s3cr3t)',
            'K=`t0k3n`',
            'loose-s3cr3t-line',
            '9fK2xLmN0pQzR7tYw==',
            'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.abc-def=',
            'sk-live.9fK2xLmN0pQ=abc',
            "TOKEN='abc"
        )
        $r = P $lineas
        $r.Count | Should -Be 8
        $texto = ($r | ForEach-Object { $_.Key; $_.Reason; Format-EnvFileBashProblem -Problem $_ }) -join "`n"
        foreach ($secreto in 'hunter2', 'swordfish', 'abc', 's3cr3t', 't0k3n', '9fK2', 'eyJ', 'sk-live', 'xLmN') {
            $texto | Should -Not -Match $secreto
        }
    }

    It "formatea línea y clave" {
        $r = P @('PORT=1', 'MSSQL_DRIVER=ODBC Driver 17')
        Format-EnvFileBashProblem -Problem $r[0] | Should -Match '^línea 2 \(MSSQL_DRIVER\): '
    }

    It "sin clave, solo la línea" {
        $r = P @('loose')
        Format-EnvFileBashProblem -Problem $r[0] | Should -Match '^línea 1: '
    }
}

Describe "Get-EnvFileBashProblem — contra el bash real" -Skip:(-not $script:BashPath) {
    # Un error tiene que ser algo que bash no carga como la asignación literal: falla, ejecuta
    # algo, o deja otro valor. Un 'ok' tiene que cargarse con 'set -e' y dar el valor esperado.
    # Así las reglas no se quedan en lo que creemos que hace bash.

    BeforeAll {
        function Invoke-BashLoad([string]$Linea, [string]$Clave) {
            $f = New-EnvFixture @($Linea)
            try {
                $script = 'set -e; cd "$1"; set -a; . ./.env.production; set +a; printf "VALUE:%s" "${!2-<unset>}"'
                $out = & $script:BashPath -c $script _ ($f.Dir -replace '\\', '/') $Clave 2>$null
                return [pscustomobject]@{ Rc = $LASTEXITCODE; Out = (@($out) -join "`n") }
            } finally {
                Remove-Item -LiteralPath $f.Dir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    It "bash carga '<Linea>' como <Clave>=<Esperado>" -ForEach @(
        @{ Linea = 'PORT=8080';                                     Clave = 'PORT';         Esperado = '8080' }
        @{ Linea = "MSSQL_DRIVER='ODBC Driver 17 for SQL Server'";  Clave = 'MSSQL_DRIVER'; Esperado = 'ODBC Driver 17 for SQL Server' }
        @{ Linea = 'GREETING="hello world"';                        Clave = 'GREETING';     Esperado = 'hello world' }
        @{ Linea = 'KEY=value # comentario';                        Clave = 'KEY';          Esperado = 'value' }
        @{ Linea = 'export NODE_ENV=production';                    Clave = 'NODE_ENV';     Esperado = 'production' }
        @{ Linea = "PASSWORD='pa`$word `$(x) ``y``'";               Clave = 'PASSWORD';     Esperado = 'pa$word $(x) `y`' }
    ) {
        P @($Linea) | Should -BeNullOrEmpty
        $r = Invoke-BashLoad $Linea $Clave
        $r.Rc | Should -Be 0
        $r.Out | Should -BeExactly "VALUE:$Esperado"
    }

    It "bash no carga '<Linea>' como <Clave>=<Literal> (y el validador lo marca)" -ForEach @(
        @{ Linea = 'MSSQL_DRIVER=ODBC Driver 17 for SQL Server'; Clave = 'MSSQL_DRIVER'; Literal = 'ODBC Driver 17 for SQL Server'; Nivel = 'error' }
        @{ Linea = 'KEY = value';                       Clave = 'KEY';  Literal = 'value';                        Nivel = 'error' }
        @{ Linea = 'MY-KEY=1';                          Clave = 'KEY';  Literal = '1';                            Nivel = 'error' }
        @{ Linea = "KEY='sin cerrar";                   Clave = 'KEY';  Literal = 'sin cerrar';                   Nivel = 'error' }
        @{ Linea = 'KEY=$(echo hacked)';                Clave = 'KEY';  Literal = '$(echo hacked)';               Nivel = 'error' }
        @{ Linea = 'URL=https://example.com/?a=1&b=2';  Clave = 'URL';  Literal = 'https://example.com/?a=1&b=2'; Nivel = 'error' }
        @{ Linea = 'KEY=a;echo hacked';                 Clave = 'KEY';  Literal = 'a;echo hacked';                Nivel = 'error' }
        @{ Linea = 'KEY=a|true';                        Clave = 'KEY';  Literal = 'a|true';                       Nivel = 'error' }
        @{ Linea = 'DB_PASS=pa$1word';                  Clave = 'DB_PASS'; Literal = 'pa$1word';                  Nivel = 'warn' }
        @{ Linea = 'JSON={"a":1}';                      Clave = 'JSON'; Literal = '{"a":1}';                      Nivel = 'warn' }
        @{ Linea = 'WIN=C:\tmp';                        Clave = 'WIN';  Literal = 'C:\tmp';                       Nivel = 'warn' }
        @{ Linea = 'EXPORT KEY=v';                      Clave = 'KEY';  Literal = 'v';                            Nivel = 'error' }
        @{ Linea = "$([char]0x212A)EY=1";              Clave = 'KEY';  Literal = '1';                            Nivel = 'error' }
        @{ Linea = 'UID=1000';                          Clave = 'UID';  Literal = '1000';                         Nivel = 'error' }
        @{ Linea = 'SHELLOPTS=x';                       Clave = 'SHELLOPTS'; Literal = 'x';                       Nivel = 'error' }
        @{ Linea = 'KEY=${MISSING_I151:?msg}';          Clave = 'KEY';  Literal = '${MISSING_I151:?msg}';         Nivel = 'error' }
        @{ Linea = 'KEY=${}';                           Clave = 'KEY';  Literal = '${}';                          Nivel = 'error' }
        @{ Linea = 'KEY=${abc';                         Clave = 'KEY';  Literal = '${abc';                        Nivel = 'error' }
        @{ Linea = 'KEY="${abc"';                       Clave = 'KEY';  Literal = '${abc';                        Nivel = 'error' }
        @{ Linea = 'KEY=${a b}';                        Clave = 'KEY';  Literal = '${a b}';                       Nivel = 'error' }
        @{ Linea = 'KEY=${a:-${b c}}';                  Clave = 'KEY';  Literal = '${a:-${b c}}';                 Nivel = 'error' }
        @{ Linea = 'KEY=~/x';                           Clave = 'KEY';  Literal = '~/x';                          Nivel = 'warn' }
        @{ Linea = 'KEY=$[1+1]';                        Clave = 'KEY';  Literal = '$[1+1]';                       Nivel = 'warn' }
        @{ Linea = "KEY=`$'it\'s'";                     Clave = 'KEY';  Literal = "`$'it\'s'";                    Nivel = 'warn' }
        @{ Linea = 'KEY=${a-b c}';                      Clave = 'KEY';  Literal = '${a-b c}';                     Nivel = 'warn' }
    ) {
        $p = P @($Linea)
        $p.Count | Should -Be 1
        $p[0].Level | Should -Be $Nivel
        $r = Invoke-BashLoad $Linea $Clave
        ($r.Rc -eq 0 -and $r.Out -ceq "VALUE:$Literal") | Should -BeFalse
    }
}

Describe "Test-EnvFileBashSourced — cuándo el env file pasa por bash" {

    BeforeAll {
        $script:Raiz = Join-Path ([IO.Path]::GetTempPath()) "envbash_root_$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Path $script:Raiz -Force | Out-Null
    }
    AfterAll { Remove-Item -LiteralPath $script:Raiz -Recurse -Force -ErrorAction SilentlyContinue }

    It "pm2 sin ecosystem: sí (Manage-NodeProcess.sh lo carga con 'set -a; . .env')" {
        Test-EnvFileBashSourced -ProcessManager pm2 -GeneratesEcosystem $false -ProjectRoot $script:Raiz | Should -BeTrue
        Test-EnvFileBashSourced -ProcessManager pm2 -GeneratesEcosystem $false | Should -BeTrue
    }

    It "systemd: no (lo lee EnvironmentFile=, no bash)" {
        Test-EnvFileBashSourced -ProcessManager systemd -GeneratesEcosystem $false | Should -BeFalse
    }

    It "pm2 con ecosystem generado (runtime.env / runtime.processes): no" {
        Test-EnvFileBashSourced -ProcessManager pm2 -GeneratesEcosystem $true | Should -BeFalse
    }

    It "fuera de git, pm2 con un ecosystem escrito a mano en la carpeta: no" {
        foreach ($f in 'ecosystem.config.json', 'ecosystem.config.cjs', 'ecosystem.config.js') {
            $p = Join-Path $script:Raiz $f
            Set-Content -LiteralPath $p -Value '{}'
            Test-EnvFileBashSourced -ProcessManager pm2 -GeneratesEcosystem $false -ProjectRoot $script:Raiz | Should -BeFalse
            Remove-Item -LiteralPath $p
        }
    }
}

Describe "Test-EnvFileBashSourced — el ecosystem que cuenta es el del commit" -Skip:(-not (Get-Command git -ErrorAction SilentlyContinue)) {
    # El paquete se arma con git archive de HEAD (Build-NodeApiPackage.sh): un ecosystem sin
    # commitear no viaja, y uno commiteado viaja aunque se haya borrado de la carpeta.

    BeforeAll {
        function Invoke-Git { & git -C $script:Repo -c user.email=test@example.com -c user.name=test @args *> $null }
        function New-Repo {
            $script:Repo = Join-Path ([IO.Path]::GetTempPath()) "envbash_git_$([guid]::NewGuid().ToString('N'))"
            New-Item -ItemType Directory -Path (Join-Path $script:Repo 'api') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $script:Repo 'web') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $script:Repo 'api/package.json') -Value '{}'
            Set-Content -LiteralPath (Join-Path $script:Repo 'web/package.json') -Value '{}'
            Invoke-Git init -q
            Invoke-Git add -A
            Invoke-Git commit -q -m init
        }
        function S([string]$Root) { Test-EnvFileBashSourced -ProcessManager pm2 -GeneratesEcosystem $false -ProjectRoot $Root }
    }
    BeforeEach { New-Repo }
    AfterEach { Remove-Item -LiteralPath $script:Repo -Recurse -Force -ErrorAction SilentlyContinue }

    It "un ecosystem sin commitear no cuenta: el release no lo lleva y bash carga el .env" {
        Set-Content -LiteralPath (Join-Path $script:Repo 'api/ecosystem.config.js') -Value 'module.exports = {}'
        S (Join-Path $script:Repo 'api') | Should -BeTrue
    }

    It "uno commiteado cuenta aunque se haya borrado de la carpeta" {
        Set-Content -LiteralPath (Join-Path $script:Repo 'api/ecosystem.config.cjs') -Value 'module.exports = {}'
        Invoke-Git add -A
        Invoke-Git commit -q -m eco
        Remove-Item -LiteralPath (Join-Path $script:Repo 'api/ecosystem.config.cjs')
        S (Join-Path $script:Repo 'api') | Should -BeFalse
    }

    It "en un monorepo se busca en la carpeta del componente, dentro del commit" {
        Set-Content -LiteralPath (Join-Path $script:Repo 'api/ecosystem.config.json') -Value '{}'
        Invoke-Git add -A
        Invoke-Git commit -q -m eco
        S (Join-Path $script:Repo 'api') | Should -BeFalse
        S (Join-Path $script:Repo 'web') | Should -BeTrue
        S $script:Repo | Should -BeTrue
    }
}

Describe "Show-EnvFileBashCheck — la fila del plan" {

    BeforeEach { $script:F = $null }
    AfterEach { if ($script:F) { Remove-Item -LiteralPath $script:F.Dir -Recurse -Force -ErrorAction SilentlyContinue } }

    It "con un error: BLOQUEANTE, línea y clave, la corrección, y -Apply no procederá" {
        $script:F = New-EnvFixture @('MACSS_DEPLOY_SSH_ALIAS=prod', 'PORT=8080', 'MSSQL_DRIVER=ODBC Driver 17 for SQL Server')
        $out = (Show-EnvFileBashCheck -EnvPath $script:F.Path -EnvFile '.env.production' -ProcessManager pm2 -GeneratesEcosystem $false 6>&1) -join "`n"
        $out | Should -Match 'BLOQUEANTE'
        $out | Should -Match "línea 3 \(MSSQL_DRIVER\)"
        $out | Should -Match "comillas simples"
        $out | Should -Match '-Apply no procederá'
        $out | Should -Not -MatchExactly 'ODBC|Driver'
    }

    It "sin problemas: OK" {
        $script:F = New-EnvFixture @('PORT=8080', "MSSQL_DRIVER='ODBC Driver 17 for SQL Server'")
        $out = (Show-EnvFileBashCheck -EnvPath $script:F.Path -EnvFile '.env.production' -ProcessManager pm2 -GeneratesEcosystem $false 6>&1) -join "`n"
        $out | Should -Match 'OK'
        $out | Should -Not -Match 'BLOQUEANTE|AVISO'
    }

    It "con un aviso: AVISO, no bloquea" {
        $script:F = New-EnvFixture @('PORT=8080', 'DB_PASS=pa$word')
        $out = (Show-EnvFileBashCheck -EnvPath $script:F.Path -EnvFile '.env' -ProcessManager pm2 -GeneratesEcosystem $false 6>&1) -join "`n"
        $out | Should -Match 'AVISO'
        $out | Should -Match 'línea 2 \(DB_PASS\)'
        $out | Should -Not -Match 'BLOQUEANTE'
        $out | Should -Not -Match 'pa\$word'
    }

    It "si bash no lo carga (systemd), no muestra nada ni devuelve nada" {
        $script:F = New-EnvFixture @('MSSQL_DRIVER=ODBC Driver 17 for SQL Server')
        $all = @(Show-EnvFileBashCheck -EnvPath $script:F.Path -EnvFile '.env' -ProcessManager systemd -GeneratesEcosystem $false 6>&1)
        $all | Should -BeNullOrEmpty
    }

    It "nunca lanza: el plan informa (ADR 0009)" {
        $script:F = New-EnvFixture @('MSSQL_DRIVER=ODBC Driver 17 for SQL Server', 'UID=1', 'K=${abc')
        { Show-EnvFileBashCheck -EnvPath $script:F.Path -EnvFile '.env' -ProcessManager pm2 -GeneratesEcosystem $false 6>$null } |
            Should -Not -Throw
    }

    It "no deja nada en el pipeline (el plan no imprime objetos sueltos)" {
        $script:F = New-EnvFixture @('MSSQL_DRIVER=ODBC Driver 17 for SQL Server')
        $r = Show-EnvFileBashCheck -EnvPath $script:F.Path -EnvFile '.env' -ProcessManager pm2 -GeneratesEcosystem $false 6>$null
        $r | Should -BeNullOrEmpty
    }
}

Describe "Assert-EnvFileBashSafe — la guardia de -Apply y -PushShared" {

    BeforeEach { $script:F = $null }
    AfterEach { if ($script:F) { Remove-Item -LiteralPath $script:F.Dir -Recurse -Force -ErrorAction SilentlyContinue } }

    It "con un error, se niega con línea y clave, nunca el valor" {
        $script:F = New-EnvFixture @('PORT=8080', 'MSSQL_DRIVER=ODBC Driver 17 for SQL Server')
        $err = $null
        try {
            Assert-EnvFileBashSafe -EnvPath $script:F.Path -EnvFile '.env.production' -Cmdlet 'Publish-DartApi' `
                -ProcessManager pm2 -GeneratesEcosystem $false 6>$null
        } catch { $err = $_.Exception.Message }
        $err | Should -Not -BeNullOrEmpty
        $err | Should -Match '^Publish-DartApi no despliega'
        $err | Should -Match "'\.env\.production'"
        $err | Should -Match 'línea 2 \(MSSQL_DRIVER\)'
        $err | Should -Match 'comillas simples'
        $err | Should -Not -MatchExactly 'ODBC|Driver'
    }

    It "sin problemas, no se niega" {
        $script:F = New-EnvFixture @('PORT=8080', "MSSQL_DRIVER='ODBC Driver 17 for SQL Server'")
        { Assert-EnvFileBashSafe -EnvPath $script:F.Path -EnvFile '.env' -Cmdlet 'Publish-NodeApi' `
            -ProcessManager pm2 -GeneratesEcosystem $false 6>$null } | Should -Not -Throw
    }

    It "un aviso se muestra, pero no se niega" {
        $script:F = New-EnvFixture @('PORT=8080', 'DB_PASS=pa$word')
        $out = (Assert-EnvFileBashSafe -EnvPath $script:F.Path -EnvFile '.env' -Cmdlet 'Publish-NodeApi' `
            -ProcessManager pm2 -GeneratesEcosystem $false 6>&1) -join "`n"
        $out | Should -Match 'AVISO'
        $out | Should -Match 'DB_PASS'
    }

    It "si bash no carga el archivo (systemd o ecosystem), no se niega" {
        $script:F = New-EnvFixture @('MSSQL_DRIVER=ODBC Driver 17 for SQL Server')
        { Assert-EnvFileBashSafe -EnvPath $script:F.Path -EnvFile '.env' -Cmdlet 'Publish-NodeApi' `
            -ProcessManager systemd -GeneratesEcosystem $false 6>$null } | Should -Not -Throw
        { Assert-EnvFileBashSafe -EnvPath $script:F.Path -EnvFile '.env' -Cmdlet 'Publish-NodeApi' `
            -ProcessManager pm2 -GeneratesEcosystem $true 6>$null } | Should -Not -Throw
    }

    It "las claves MACSS_DEPLOY_* no viajan, así que no se revisan" {
        $script:F = New-EnvFixture @('MACSS_DEPLOY_SSH_ALIAS=my alias', 'PORT=8080')
        { Assert-EnvFileBashSafe -EnvPath $script:F.Path -EnvFile '.env' -Cmdlet 'Publish-NodeApi' `
            -ProcessManager pm2 -GeneratesEcosystem $false 6>$null } | Should -Not -Throw
    }

    It "sin el archivo no se niega (lo exige otra validación, o vive en shared/)" {
        { Assert-EnvFileBashSafe -EnvPath (Join-Path ([IO.Path]::GetTempPath()) 'no-existe.env') -EnvFile '.env' `
            -Cmdlet 'Publish-NodeApi' -ProcessManager pm2 -GeneratesEcosystem $false 6>$null } | Should -Not -Throw
    }
}

Describe "Cableado en Publish-NodeApi y Publish-DartApi" {

    BeforeAll {
        function Get-Block([string]$Source, [string]$Name, [string]$Next) {
            $i = $Source.IndexOf("'$Name' {")
            $j = $Source.IndexOf("'$Next' {", $i + 1)
            $i | Should -BeGreaterThan 0
            $j | Should -BeGreaterThan $i
            return $Source.Substring($i, $j - $i)
        }
        $node = Get-Content "$PSScriptRoot/../Functions/Publish-NodeApi.ps1" -Raw
        $dart = Get-Content "$PSScriptRoot/../Functions/Publish-DartApi.ps1" -Raw
        $script:Blocks = @{
            NodeApply  = Get-Block $node 'Apply' 'Plan'
            NodePlan   = Get-Block $node 'Plan' 'PushShared'
            NodePush   = $node.Substring($node.IndexOf("'PushShared' {"))
            DartApply  = Get-Block $dart 'Apply' 'Plan'
            DartPlan   = Get-Block $dart 'Plan' 'PushShared'
            DartPush   = $dart.Substring($dart.IndexOf("'PushShared' {"))
        }
    }

    It "<Bloque>: -Plan muestra la revisión" -ForEach @(@{ Bloque = 'NodePlan' }, @{ Bloque = 'DartPlan' }) {
        $script:Blocks[$Bloque] | Should -Match 'Show-EnvFileBashCheck'
    }

    It "<Bloque>: Install-NodeApi.sh recibe el process manager y su código 9 tiene su mensaje" -ForEach @(
        @{ Bloque = 'NodeApply' }, @{ Bloque = 'DartApply' }
    ) {
        $b = $script:Blocks[$Bloque]
        $i = $b.IndexOf('"Install-NodeApi.sh"')
        $i | Should -BeGreaterThan 0
        $placeholders = $b.Substring($i, $b.IndexOf('Invoke-RemoteScript', $i) - $i)
        $placeholders | Should -Match "'__PROCESS_MANAGER__'\s*=\s*\`$processManager"
        $b | Should -Match '\$exitCode -eq 9\)'
    }

    It "<Bloque>: se niega antes de confirmar, compilar o subir nada" -ForEach @(
        @{ Bloque = 'NodeApply'; Antes = @('Confirm-MacssChange', 'Invoke-NodeApiLinuxBuild', 'Invoke-RemoteCopy', 'Invoke-RemoteScript') }
        @{ Bloque = 'DartApply'; Antes = @('Confirm-MacssChange', 'Invoke-DartApiCompile', 'Invoke-RemoteCopy', 'Invoke-RemoteScript') }
        @{ Bloque = 'NodePush';  Antes = @('Confirm-MacssChange', 'Invoke-RemoteCopy') }
        @{ Bloque = 'DartPush';  Antes = @('Confirm-MacssChange', 'Invoke-RemoteCopy') }
    ) {
        $b = $script:Blocks[$Bloque]
        $i = $b.IndexOf('Assert-EnvFileBashSafe')
        $i | Should -BeGreaterThan 0
        foreach ($paso in $Antes) {
            $j = $b.IndexOf($paso)
            $j | Should -BeGreaterThan 0
            $i | Should -BeLessThan $j -Because "la revisión va antes de $paso"
        }
    }
}

Describe "Manage-NodeProcess.sh — probar la carga antes de tocar el proceso" {

    BeforeAll {
        $s = Get-Content "$PSScriptRoot/../Private/scripts/Manage-NodeProcess.sh" -Raw
        $script:Direct = $s.Substring($s.IndexOf('# Direct path'))
    }

    It "la carga de prueba va antes de 'pm2 delete'" {
        $i = $script:Direct.IndexOf('ENV_LOAD_RC')
        $i | Should -BeGreaterThan 0
        $i | Should -BeLessThan $script:Direct.IndexOf('pm2 delete "$NAME"')
    }

    It "no imprime el mensaje de bash (puede citar parte de un valor)" {
        $script:Direct | Should -Match '2>&1 >/dev/null'
        $script:Direct | Should -Not -Match 'echo "\$ENV_LOAD_ERR"'
    }
}

Describe "Install-NodeApi.sh — probar la carga antes de mover 'current'" {
    # Un shared/.env no pasa por la revisión local de -Apply (vive en el servidor). Si bash no lo
    # carga, el despliegue se detiene antes de mover 'current', con la app como estaba.

    BeforeAll {
        $script:Install = (Get-Content "$PSScriptRoot/../Private/scripts/Install-NodeApi.sh" -Raw) -replace "`r`n", "`n"
    }

    It "recibe el process manager; sin reemplazar, no revisa nada" {
        $script:Install | Should -Match 'PROCESS_MANAGER="__PROCESS_MANAGER__"'
        $script:Install | Should -Match 'case "\$PROCESS_MANAGER" in __\*__\) PROCESS_MANAGER="";; esac'
        $script:Install | Should -Match '\[ "\$PROCESS_MANAGER" = "pm2" \]'
    }

    It "la carga de prueba va después de enlazar los shared paths y antes de mover 'current'" {
        $i = $script:Install.IndexOf('ENV_LOAD_RC')
        $i | Should -BeGreaterThan $script:Install.IndexOf('ln -sfn "$SRC" "$DEST"')
        $i | Should -BeLessThan $script:Install.IndexOf('mv -T "$CURRENT_LINK.tmp-$$" "$CURRENT_LINK"')
    }

    It "sale con 9 y no imprime el mensaje de bash (puede citar parte de un valor)" {
        $script:Install | Should -Match '(?m)^\s+exit 9$'
        $script:Install | Should -Match '2>&1 >/dev/null'
        $script:Install | Should -Not -Match 'echo "\$ENV_LOAD_ERR"'
    }

    It "se salta la revisión si el release trae un ecosystem (pm2 no carga el .env con bash)" {
        foreach ($f in 'ecosystem.config.json', 'ecosystem.config.cjs', 'ecosystem.config.js') {
            $script:Install | Should -Match ([regex]::Escape("`$RELEASE_DIR/$f"))
        }
    }
}
