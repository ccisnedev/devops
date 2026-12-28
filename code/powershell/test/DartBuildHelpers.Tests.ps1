# DartBuildHelpers.Tests.ps1
# Las piezas puras de Invoke-DartBuild (ADR 0029): de donde sale el nombre del binario, que
# entrypoint se compila, como se pasan los defines y como se reconoce el binario producido.

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"
    . "$PSScriptRoot/../Private/FlutterBuildEnv.ps1"
    . "$PSScriptRoot/../Private/DartApiHelpers.ps1"
    . "$PSScriptRoot/../Private/DartBuildHelpers.ps1"

    function New-BuildEnv {
        param([System.Collections.IDictionary]$Defines)
        $d = [ordered]@{}
        foreach ($k in $Defines.Keys) { $d[$k] = $Defines[$k] }
        return [pscustomobject]@{ Path = 'C:\x\.env.uat'; Flavor = $null; Defines = $d; SecretLikeKeys = @() }
    }
}

Describe 'Resolve-DartBinaryName' {
    It 'toma el nombre de la clave *_BINARY_NAME del env file' {
        $e = New-BuildEnv ([ordered]@{ MA_FLAVOR = 'uat'; MA_BINARY_NAME = 'ma-uat' })
        Resolve-DartBinaryName -BuildEnv $e -PackageName 'mesaayuda_cli' | Should -Be 'ma-uat'
    }

    It 'acepta BINARY_NAME sin prefijo' {
        $e = New-BuildEnv ([ordered]@{ BINARY_NAME = 'skillwire' })
        Resolve-DartBinaryName -BuildEnv $e -PackageName 'x' | Should -Be 'skillwire'
    }

    It 'sin env file ni -Name usa el name del pubspec' {
        Resolve-DartBinaryName -PackageName 'macss_cli' | Should -Be 'macss_cli'
    }

    It 'sin clave *_BINARY_NAME en el env file usa el name del pubspec' {
        $e = New-BuildEnv ([ordered]@{ API_URL = 'https://x' })
        Resolve-DartBinaryName -BuildEnv $e -PackageName 'inquiry' | Should -Be 'inquiry'
    }

    It '-Name sin env file manda' {
        Resolve-DartBinaryName -Name 'inq' -PackageName 'inquiry' | Should -Be 'inq'
    }

    It '-Name igual al del env file se acepta' {
        $e = New-BuildEnv ([ordered]@{ MA_BINARY_NAME = 'ma-uat' })
        Resolve-DartBinaryName -BuildEnv $e -Name 'ma-uat' -PackageName 'x' | Should -Be 'ma-uat'
    }

    It '-Name distinto del env file falla: el binario se llamaria distinto de lo que cree ser' {
        $e = New-BuildEnv ([ordered]@{ MA_BINARY_NAME = 'ma-uat' })
        { Resolve-DartBinaryName -BuildEnv $e -Name 'ma' -PackageName 'x' } |
            Should -Throw '*MA_BINARY_NAME*ma-uat*-Name*ma*'
    }

    It 'dos claves *_BINARY_NAME fallan nombrandolas' {
        $e = New-BuildEnv ([ordered]@{ MA_BINARY_NAME = 'ma'; OTRO_BINARY_NAME = 'otro' })
        { Resolve-DartBinaryName -BuildEnv $e -PackageName 'x' } |
            Should -Throw '*MA_BINARY_NAME*OTRO_BINARY_NAME*'
    }

    It 'una clave *_BINARY_NAME vacia falla: no cae al nombre de produccion' {
        $e = New-BuildEnv ([ordered]@{ MA_BINARY_NAME = '  ' })
        { Resolve-DartBinaryName -BuildEnv $e -PackageName 'ma' } | Should -Throw '*MA_BINARY_NAME*vac*'
    }

    It 'rechaza un nombre con separadores de ruta o espacios' {
        { Resolve-DartBinaryName -Name '..\ma' -PackageName 'x' } | Should -Throw "*'..\ma'*"
        { Resolve-DartBinaryName -Name 'ma uat' -PackageName 'x' } | Should -Throw "*'ma uat'*"
    }

    It 'rechaza un nombre con .exe: la extension la pone el cmdlet segun el sistema' {
        { Resolve-DartBinaryName -Name 'ma.exe' -PackageName 'x' } | Should -Throw '*.exe*'
    }
}

Describe 'Resolve-DartEntrypoint' {
    BeforeEach {
        $script:root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 6))
        New-Item -ItemType Directory -Path (Join-Path $script:root 'bin') -Force | Out-Null
    }

    It 'prefiere bin/<paquete>.dart, como dart run' {
        'mesaayuda_cli.dart', 'otro.dart' | ForEach-Object { New-Item -ItemType File -Path (Join-Path $script:root "bin/$_") | Out-Null }
        Resolve-DartEntrypoint -ProjectRoot $script:root -PackageName 'mesaayuda_cli' | Should -Be 'bin/mesaayuda_cli.dart'
    }

    It 'si bin/ tiene un solo .dart, usa ese' {
        New-Item -ItemType File -Path (Join-Path $script:root 'bin/ma.dart') | Out-Null
        Resolve-DartEntrypoint -ProjectRoot $script:root -PackageName 'mesaayuda_cli' | Should -Be 'bin/ma.dart'
    }

    It 'si hay varios y ninguno es el del paquete, falla listandolos y pide -Target' {
        'a.dart', 'b.dart' | ForEach-Object { New-Item -ItemType File -Path (Join-Path $script:root "bin/$_") | Out-Null }
        { Resolve-DartEntrypoint -ProjectRoot $script:root -PackageName 'x' } | Should -Throw '*a.dart*b.dart*-Target*'
    }

    It 'sin bin/*.dart falla' {
        { Resolve-DartEntrypoint -ProjectRoot $script:root -PackageName 'x' } | Should -Throw '*bin*-Target*'
    }

    It '-Target existente se usa tal cual, con barras normales' {
        New-Item -ItemType Directory -Path (Join-Path $script:root 'tool') | Out-Null
        New-Item -ItemType File -Path (Join-Path $script:root 'tool/main.dart') | Out-Null
        Resolve-DartEntrypoint -ProjectRoot $script:root -PackageName 'x' -Target 'tool\main.dart' | Should -Be 'tool/main.dart'
    }

    It '-Target inexistente falla nombrandolo' {
        { Resolve-DartEntrypoint -ProjectRoot $script:root -PackageName 'x' -Target 'bin/nope.dart' } | Should -Throw '*bin/nope.dart*'
    }
}

Describe 'ConvertTo-DartDefineArguments' {
    It 'un -DCLAVE=valor por define, en orden' {
        $a = ConvertTo-DartDefineArguments -Defines ([ordered]@{ MA_API_BASE = 'https://uat.example/api'; MA_FLAVOR = 'uat' })
        $a | Should -Be @('-DMA_API_BASE=https://uat.example/api', '-DMA_FLAVOR=uat')
    }

    It 'sin defines, ningun argumento' {
        @(ConvertTo-DartDefineArguments -Defines ([ordered]@{})) | Should -HaveCount 0
    }

    It 'rechaza un valor con coma, nombrando la clave y no el valor' {
        # dart compile exe parte -D en las comas: -DX=a,b compila X='a' sin error.
        { ConvertTo-DartDefineArguments -Defines ([ordered]@{ MA_SCOPES = 'valor-secreto,b' }) } |
            Should -Throw '*MA_SCOPES*coma*'
        try { ConvertTo-DartDefineArguments -Defines ([ordered]@{ MA_SCOPES = 'valor-secreto,b' }) }
        catch { "$_" | Should -Not -BeLike '*valor-secreto*' }
    }
}

Describe 'Get-DartBinaryFileName' {
    It 'windows lleva .exe' { Get-DartBinaryFileName -Name 'ma-uat' -TargetOs 'windows' | Should -Be 'ma-uat.exe' }
    It 'linux no lleva extension' { Get-DartBinaryFileName -Name 'ma-uat' -TargetOs 'linux' | Should -Be 'ma-uat' }
    It 'macos no lleva extension' { Get-DartBinaryFileName -Name 'ma' -TargetOs 'macos' | Should -Be 'ma' }
}

Describe 'Test-DartBinaryFormat' {
    BeforeAll {
        function New-Bin([byte[]]$Head) {
            $p = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            [System.IO.File]::WriteAllBytes($p, $Head + [byte[]](0, 0, 0, 0))
            return $p
        }
    }

    It 'windows: reconoce un PE (MZ)' {
        Test-DartBinaryFormat -Path (New-Bin ([byte[]](0x4D, 0x5A))) -TargetOs 'windows' | Should -BeTrue
    }

    It 'linux: reconoce un ELF' {
        Test-DartBinaryFormat -Path (New-Bin ([byte[]](0x7F, 0x45, 0x4C, 0x46))) -TargetOs 'linux' | Should -BeTrue
    }

    It 'linux: un PE no es lo pedido' {
        Test-DartBinaryFormat -Path (New-Bin ([byte[]](0x4D, 0x5A))) -TargetOs 'linux' | Should -BeFalse
    }

    It 'windows: un ELF no es lo pedido' {
        Test-DartBinaryFormat -Path (New-Bin ([byte[]](0x7F, 0x45, 0x4C, 0x46))) -TargetOs 'windows' | Should -BeFalse
    }

    It 'un archivo inexistente no es un binario' {
        Test-DartBinaryFormat -Path (Join-Path $TestDrive 'nope') -TargetOs 'windows' | Should -BeFalse
    }
}

Describe 'Get-DartHostOs' {
    It 'devuelve el sistema del equipo' {
        $expected = if ($IsWindows -or $env:OS -eq 'Windows_NT') { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' }
        Get-DartHostOs | Should -Be $expected
    }
}
