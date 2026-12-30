# FlutterBundleHelpers.Tests.ps1
# Los helpers de `Invoke-FlutterBuild -AppBundle` (ADR 0032): dónde deja Gradle el .aab y con qué
# certificado quedó firmado. `keytool` se simula con certificados generados aquí mismo, con el
# formato de salida del JDK 21 (`keytool -printcert -rfc -jarfile`).

BeforeAll {
    Import-Module "$PSScriptRoot\..\macss-devops.psd1" -Force
    # Pester solo simula comandos que existen: en una máquina sin JDK se define un stub.
    if (-not (Get-Command keytool -ErrorAction SilentlyContinue)) { function global:keytool {} }

    function New-PemCertificate([string]$Subject) {
        $rsa = [System.Security.Cryptography.RSA]::Create(2048)
        $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
            $Subject, $rsa, [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $cert = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(1))
        $body = [Convert]::ToBase64String($cert.RawData, 'InsertLineBreaks') -split "`r?`n"
        return @('-----BEGIN CERTIFICATE-----') + $body + @('-----END CERTIFICATE-----')
    }

    function New-BundleFile([string]$RelativePath) {
        $path = Join-Path $script:out $RelativePath
        New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
        New-Item -ItemType File -Path $path -Force | Out-Null
        return $path
    }
}

Describe 'Resolve-FlutterBundleOutput' {
    BeforeEach { $script:out = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')) }

    It 'sin flavor: release/app-release.aab' {
        $expected = New-BundleFile 'release/app-release.aab'
        InModuleScope macss-devops -Parameters @{ Out = $script:out } {
            param($Out) Resolve-FlutterBundleOutput -OutputDir $Out
        } | Should -Be (Get-Item $expected).FullName
    }

    It 'con flavor: {flavor}Release/app-{flavor}-release.aab, aunque haya otros' {
        New-BundleFile 'release/app-release.aab' | Out-Null
        New-BundleFile 'demoRelease/app-demo-release.aab' | Out-Null
        $expected = New-BundleFile 'uatRelease/app-uat-release.aab'
        InModuleScope macss-devops -Parameters @{ Out = $script:out } {
            param($Out) Resolve-FlutterBundleOutput -OutputDir $Out -Flavor uat
        } | Should -Be (Get-Item $expected).FullName
    }

    It 'no distingue mayúsculas en el flavor: Gradle conserva las del proyecto' {
        $expected = New-BundleFile 'uatPeruRelease/app-uatPeru-release.aab'
        InModuleScope macss-devops -Parameters @{ Out = $script:out } {
            param($Out) Resolve-FlutterBundleOutput -OutputDir $Out -Flavor UatPeru
        } | Should -Be (Get-Item $expected).FullName
    }

    It 'sin flavor en un proyecto con flavors, el error lo dice' {
        New-BundleFile 'devRelease/app-dev-release.aab' | Out-Null
        { InModuleScope macss-devops -Parameters @{ Out = $script:out } {
            param($Out) Resolve-FlutterBundleOutput -OutputDir $Out } } |
            Should -Throw '*app-dev-release.aab*declare MACSS_FLUTTER_FLAVOR*'
    }

    It 'falla si la carpeta no existe' {
        { InModuleScope macss-devops -Parameters @{ Out = $script:out } {
            param($Out) Resolve-FlutterBundleOutput -OutputDir $Out -Flavor uat } } |
            Should -Throw '*uatRelease*(ninguno)*'
    }
}

Describe 'Resolve-Keytool' {
    BeforeEach {
        $script:javaHome = $env:JAVA_HOME
        $script:jdk = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $script:jdk 'bin') -Force | Out-Null
    }
    AfterEach { $env:JAVA_HOME = $script:javaHome }

    It 'usa el de JAVA_HOME' {
        $name = if ($IsWindows -or $env:OS -eq 'Windows_NT') { 'keytool.exe' } else { 'keytool' }
        $tool = Join-Path $script:jdk "bin/$name"
        New-Item -ItemType File -Path $tool | Out-Null
        $env:JAVA_HOME = $script:jdk
        $found = InModuleScope macss-devops { Resolve-Keytool }
        (Get-Item $found).FullName | Should -Be (Get-Item $tool).FullName
    }

    It 'sin JAVA_HOME usa el del PATH' {
        $env:JAVA_HOME = $null
        Mock -ModuleName macss-devops Get-Command { [pscustomobject]@{ Source = '/jdk/bin/keytool' } } -ParameterFilter { $Name -eq 'keytool' }
        InModuleScope macss-devops { Resolve-Keytool } | Should -Be '/jdk/bin/keytool'
    }

    It 'si no está en ninguno de los dos, falla y dice cómo resolverlo' {
        $env:JAVA_HOME = $script:jdk
        Mock -ModuleName macss-devops Get-Command { } -ParameterFilter { $Name -eq 'keytool' }
        { InModuleScope macss-devops { Resolve-Keytool } } | Should -Throw '*keytool*JAVA_HOME*'
    }
}

Describe 'Get-JarSignerSubject' {
    BeforeEach {
        $script:out = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:aab = New-BundleFile 'app-release.aab'
    }

    It 'devuelve el sujeto de cada certificado, leído del PEM y no del texto traducido' {
        $script:text = @('Firmante #1:', '', 'Certificado #1:', 'Propietario: CN=otro') +
            (New-PemCertificate 'CN=Upload, O=Example') + @('') + (New-PemCertificate 'CN=Android Debug, O=Android, C=US')
        Mock -ModuleName macss-devops keytool { $global:LASTEXITCODE = 0; $script:text }
        $subjects = @(InModuleScope macss-devops -Parameters @{ Aab = $script:aab } {
            param($Aab) Get-JarSignerSubject -Path $Aab -Keytool keytool })
        $subjects | Should -Be @('CN=Upload, O=Example', 'CN=Android Debug, O=Android, C=US')
        Should -Invoke -ModuleName macss-devops keytool -Times 1 -Exactly -ParameterFilter {
            ($args -join ' ') -eq "-printcert -rfc -jarfile $script:aab"
        }
    }

    It 'sin firma no devuelve nada (keytool termina con 0)' {
        Mock -ModuleName macss-devops keytool { $global:LASTEXITCODE = 0; 'Not a signed jar file' }
        @(InModuleScope macss-devops -Parameters @{ Aab = $script:aab } {
            param($Aab) Get-JarSignerSubject -Path $Aab -Keytool keytool }) | Should -HaveCount 0
    }

    It 'si keytool falla, falla con lo que dijo keytool' {
        Mock -ModuleName macss-devops keytool { $global:LASTEXITCODE = 1; 'keytool error: java.util.zip.ZipException' }
        { InModuleScope macss-devops -Parameters @{ Aab = $script:aab } {
            param($Aab) Get-JarSignerSubject -Path $Aab -Keytool keytool } } | Should -Throw '*ZipException*'
    }
}

Describe 'Assert-FlutterBundleSigning' {
    BeforeAll {
        function Invoke-Assert([string[]]$Subjects, [switch]$Allow) {
            $script:subjects = $Subjects
            Mock -ModuleName macss-devops Get-JarSignerSubject { $script:subjects }
            InModuleScope macss-devops -Parameters @{ Allow = [bool]$Allow } {
                param($Allow)
                Assert-FlutterBundleSigning -Path 'x.aab' -Keytool keytool -AllowDebugSigning:$Allow 6>$null
            }
        }
    }

    It 'acepta un certificado que no es el de debug' {
        { Invoke-Assert @('CN=Upload, O=Example') } | Should -Not -Throw
    }

    It 'rechaza el de debug en cualquier orden de atributos: <_>' -ForEach @(
        'CN=Android Debug, O=Android, C=US', 'C=US, O=Android, CN=Android Debug', 'CN=Android Debug') {
        { Invoke-Assert @($_) } | Should -Throw '*debug*android/key.properties*-AllowDebugSigning*'
    }

    It 'no confunde un nombre que solo empieza igual' {
        { Invoke-Assert @('CN=Android Debugging Tools, O=Example') } | Should -Not -Throw
    }

    It 'con -AllowDebugSigning acepta el de debug y avisa' {
        $warnings = Invoke-Assert @('CN=Android Debug') -Allow 3>&1
        "$warnings" | Should -BeLike '*debug*Google Play*'
    }

    It 'un archivo sin firma falla, también con -AllowDebugSigning' {
        { Invoke-Assert @() } | Should -Throw '*no tiene firma*'
        { Invoke-Assert @() -Allow } | Should -Throw '*no tiene firma*'
    }
}
