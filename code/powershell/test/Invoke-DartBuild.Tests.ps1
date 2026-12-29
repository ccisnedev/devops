# Invoke-DartBuild.Tests.ps1
# Lo que Invoke-DartBuild le pasa a `dart` con y sin -EnvFile (ADR 0029). `dart` se simula: el
# mock registra los argumentos y deja en la ruta de -o un archivo con la cabecera del sistema
# pedido (ELF con --target-os=linux, PE en otro caso), como el compilador real.

BeforeAll {
    Import-Module "$PSScriptRoot\..\macss-devops.psd1" -Force
    # Pester solo simula comandos que existen: en una maquina sin Dart se define un stub.
    if (-not (Get-Command dart -ErrorAction SilentlyContinue)) { function global:dart {} }

    function New-DartProject {
        $dir = Join-Path $TestDrive "cli_$([guid]::NewGuid().ToString('N').Substring(0,6))"
        New-Item -ItemType Directory -Path (Join-Path $dir 'bin') -Force | Out-Null
        Set-Content -Path (Join-Path $dir 'pubspec.yaml') -Value "name: mesaayuda_cli`nversion: 0.3.0" -Encoding UTF8
        Set-Content -Path (Join-Path $dir 'bin/mesaayuda_cli.dart') -Value 'void main() {}' -Encoding UTF8
        return $dir
    }

    $script:uat = @('MA_FLAVOR=uat', 'MA_API_BASE=https://uat.example.com/api', 'MA_BINARY_NAME=ma-uat',
                    'MACSS_DEPLOY_SSH_ALIAS=uat')
}

Describe 'Invoke-DartBuild — nombre en el modulo' {
    # Private/ se carga despues de Functions/: la funcion privada de Publish-DartApi, que se
    # llamaba igual, reemplazaba al cmdlet sin error.
    It 'el comando exportado es el cmdlet y no el helper de Publish-DartApi' {
        $cmd = Get-Command Invoke-DartBuild -Module macss-devops
        $cmd.Parameters.Keys | Should -Contain 'EnvFile'
        $cmd.Parameters.Keys | Should -Not -Contain 'AppVersion'
    }

    It 'el helper de Publish-DartApi sigue disponible como Invoke-DartApiCompile' {
        $helper = (Get-Module macss-devops).Invoke({ Get-Command Invoke-DartApiCompile -ErrorAction SilentlyContinue })
        $helper | Should -Not -BeNullOrEmpty
        $helper.Parameters.Keys | Should -Contain 'AppVersion'
    }
}

Describe 'Invoke-DartBuild' {
    BeforeEach {
        $script:calls = [System.Collections.Generic.List[object]]::new()
        $script:proj = New-DartProject
        Push-Location $script:proj

        Mock -ModuleName macss-devops dart {
            $argList = @($args | ForEach-Object { "$_" })
            $script:calls.Add($argList)
            if ($argList[0] -eq 'compile') {
                $out = $argList[[array]::IndexOf($argList, '-o') + 1]
                $head = if ($argList -contains '--target-os=linux') { [byte[]](0x7F, 0x45, 0x4C, 0x46) } else { [byte[]](0x4D, 0x5A, 0x90, 0x00) }
                [System.IO.File]::WriteAllBytes($out, $head + [byte[]](1, 2, 3, 4))
            }
            $global:LASTEXITCODE = 0
        }
    }

    AfterEach { Pop-Location }

    It 'con .env.uat compila ma-uat con los defines del archivo, sin las MACSS_*' {
        Set-Content -Path '.env.uat' -Value $script:uat -Encoding UTF8
        $r = Invoke-DartBuild -EnvFile .env.uat -TargetOs windows 6>$null

        $script:calls | Should -HaveCount 2
        $script:calls[0] | Should -Be @('pub', 'get')
        $c = $script:calls[1]
        $c[0..2] | Should -Be @('compile', 'exe', 'bin/mesaayuda_cli.dart')
        $c[[array]::IndexOf($c, '-o') + 1] | Should -Be (Join-Path $script:proj 'release\ma-uat.exe')
        $c | Should -Contain '-DMA_FLAVOR=uat'
        $c | Should -Contain '-DMA_API_BASE=https://uat.example.com/api'
        $c | Should -Contain '-DMA_BINARY_NAME=ma-uat'
        ($c -like '-DMACSS_*') | Should -BeNullOrEmpty

        $r.Name | Should -Be 'ma-uat'
        $r.Path | Should -Be (Join-Path $script:proj 'release\ma-uat.exe')
        $r.TargetOs | Should -Be 'windows'
        $r.Defines | Should -Be @('MA_API_BASE', 'MA_BINARY_NAME', 'MA_FLAVOR')
        Test-Path 'release/ma-uat.exe' | Should -BeTrue
    }

    It 'sin -TargetOs compila para el sistema del equipo (en Windows, ma-uat.exe)' -Skip:(-not ($IsWindows -or $env:OS -eq 'Windows_NT')) {
        Set-Content -Path '.env.uat' -Value $script:uat -Encoding UTF8
        $r = Invoke-DartBuild -EnvFile .env.uat 6>$null
        $script:calls[1] | Should -Not -Contain '--target-os=windows'
        ($script:calls[1] -like '--target-*') | Should -BeNullOrEmpty
        $r.Path | Should -BeLike '*\release\ma-uat.exe'
    }

    It 'uat, produccion y dev conviven en release/ con su nombre' {
        Set-Content -Path '.env.uat' -Value $script:uat -Encoding UTF8
        Set-Content -Path '.env.production' -Value @('MA_FLAVOR=production', 'MA_API_BASE=https://x/api', 'MA_BINARY_NAME=ma') -Encoding UTF8
        Set-Content -Path '.env.dev' -Value @('MA_FLAVOR=dev', 'MA_API_BASE=http://localhost:8081/api', 'MA_BINARY_NAME=ma-dev') -Encoding UTF8
        '.env.uat', '.env.production', '.env.dev' | ForEach-Object { Invoke-DartBuild -EnvFile $_ -TargetOs windows 6>$null | Out-Null }
        (Get-ChildItem release -Name | Sort-Object) | Should -Be @('ma-dev.exe', 'ma-uat.exe', 'ma.exe')
    }

    It 'sin -EnvFile compila sin defines, con el nombre del pubspec' {
        $r = Invoke-DartBuild -TargetOs windows 6>$null
        ($script:calls[1] -like '-D*') | Should -BeNullOrEmpty
        $r.Name | Should -Be 'mesaayuda_cli'
        Test-Path 'release/mesaayuda_cli.exe' | Should -BeTrue
    }

    It '-Name y -OutputDir eligen nombre y carpeta' {
        $r = Invoke-DartBuild -Name 'ma-local' -OutputDir 'dist' -TargetOs windows 6>$null
        $r.Path | Should -Be (Join-Path $script:proj 'dist\ma-local.exe')
        Test-Path 'dist/ma-local.exe' | Should -BeTrue
    }

    It '-Target elige el entrypoint' {
        Set-Content -Path 'bin/otro.dart' -Value 'void main() {}' -Encoding UTF8
        Invoke-DartBuild -Target bin/otro.dart -TargetOs windows 6>$null | Out-Null
        $script:calls[1][2] | Should -Be 'bin/otro.dart'
    }

    It '-TargetOs linux compila cruzado, sin .exe, y verifica el ELF' {
        Set-Content -Path '.env.uat' -Value $script:uat -Encoding UTF8
        $r = Invoke-DartBuild -EnvFile .env.uat -TargetOs linux -TargetArch arm64 6>$null
        $script:calls[1] | Should -Contain '--target-os=linux'
        $script:calls[1] | Should -Contain '--target-arch=arm64'
        $r.Path | Should -Be (Join-Path $script:proj 'release\ma-uat')
        $r.TargetArch | Should -Be 'arm64'
    }

    It '-TargetArch sin -TargetOs falla antes de compilar' {
        { Invoke-DartBuild -TargetArch arm64 6>$null } | Should -Throw '*-TargetOs*'
        $script:calls | Should -HaveCount 0
    }

    It 'reemplaza el binario anterior del mismo nombre' {
        New-Item -ItemType Directory -Path release | Out-Null
        Set-Content -Path 'release/mesaayuda_cli.exe' -Value 'viejo'
        Invoke-DartBuild -TargetOs windows 6>$null | Out-Null
        [System.IO.File]::ReadAllBytes((Join-Path $script:proj 'release/mesaayuda_cli.exe'))[0] | Should -Be 0x4D
    }

    It 'avisa si una clave parece un secreto, sin bloquear' {
        Set-Content -Path '.env.uat' -Value @('MA_FLAVOR=uat', 'MA_API_KEY=x') -Encoding UTF8
        Invoke-DartBuild -EnvFile .env.uat -TargetOs windows -WarningVariable w -WarningAction SilentlyContinue 6>$null | Out-Null
        ($w -join "`n") | Should -BeLike '*MA_API_KEY*'
        $script:calls | Should -HaveCount 2
    }

    It 'falla antes de compilar si un valor tiene coma' {
        Set-Content -Path '.env.uat' -Value @('MA_SCOPES=a,b') -Encoding UTF8
        { Invoke-DartBuild -EnvFile .env.uat 6>$null } | Should -Throw '*MA_SCOPES*coma*'
        $script:calls | Should -HaveCount 0
    }

    It 'falla antes de compilar si el env file no existe' {
        { Invoke-DartBuild -EnvFile .env.nope 6>$null } | Should -Throw '*.env.nope*'
        $script:calls | Should -HaveCount 0
    }

    It 'falla si no hay pubspec.yaml' {
        Remove-Item pubspec.yaml
        { Invoke-DartBuild 6>$null } | Should -Throw '*pubspec.yaml*'
        $script:calls | Should -HaveCount 0
    }

    It 'falla si dart pub get termina con error' {
        Mock -ModuleName macss-devops dart { $global:LASTEXITCODE = 65 }
        { Invoke-DartBuild -TargetOs windows 6>$null } | Should -Throw '*dart pub get*65*'
    }

    It 'falla si dart compile exe termina con error, y muestra su salida' {
        Mock -ModuleName macss-devops dart {
            if ("$($args[0])" -eq 'compile') { "'dart compile' does not support build hooks, use 'dart build' instead."; $global:LASTEXITCODE = 64 }
            else { $global:LASTEXITCODE = 0 }
        }
        { Invoke-DartBuild -TargetOs windows 6>$null } | Should -Throw '*dart compile exe*64*'
    }

    It 'falla si el binario no es del sistema pedido' {
        Mock -ModuleName macss-devops dart {
            $argList = @($args | ForEach-Object { "$_" })
            if ($argList[0] -eq 'compile') {
                $out = $argList[[array]::IndexOf($argList, '-o') + 1]
                [System.IO.File]::WriteAllBytes($out, [byte[]](0x4D, 0x5A, 0, 0))
            }
            $global:LASTEXITCODE = 0
        }
        { Invoke-DartBuild -TargetOs linux 6>$null } | Should -Throw '*no es un binario de linux*'
    }
}

# Mismo contrato que Invoke-FlutterBuild (ADR 0018 §8): String.fromEnvironment sin define devuelve
# '' y dart compile exe no falla, asi que un CLI saldria apuntando a una API vacia.
Describe 'Invoke-DartBuild — contrato .env.example' {
    BeforeEach {
        $script:calls = [System.Collections.Generic.List[object]]::new()
        $script:proj = New-DartProject
        Push-Location $script:proj
        Mock -ModuleName macss-devops dart { $script:calls.Add(@($args)); $global:LASTEXITCODE = 0 }
        Set-Content -Path '.env.example' -Encoding UTF8 -Value @('MA_FLAVOR=', 'MA_API_BASE=', 'MA_BINARY_NAME=')
    }

    AfterEach { Pop-Location }

    It 'con .env.example y sin -EnvFile falla antes de compilar' {
        { Invoke-DartBuild 6>$null } | Should -Throw '*MA_FLAVOR, MA_API_BASE, MA_BINARY_NAME*-EnvFile*'
        $script:calls | Should -HaveCount 0
    }

    It 'falla si al env file le falta una clave del contrato' {
        Set-Content -Path '.env.uat' -Encoding UTF8 -Value @('MA_FLAVOR=uat', 'MA_BINARY_NAME=ma-uat')
        { Invoke-DartBuild -EnvFile .env.uat 6>$null } | Should -Throw '*Faltan en .env.uat*MA_API_BASE*'
        $script:calls | Should -HaveCount 0
    }
}
