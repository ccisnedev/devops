# AppGoogleHelpers.Tests.ps1
# ADR 0028: lógica de Publish-AppGoogle. Sin gcloud y sin red.
# Cubre lo local (env file, pubspec.yaml, paquete .aab y notas de la versión), la identidad,
# la traducción de los errores de la API, las pistas, la decisión y la subida por partes.

BeforeAll {
    Get-Module 'macss-devops' -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force

    $script:root = Join-Path ([IO.Path]::GetTempPath()) ("ag-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $script:root | Out-Null

    function New-AgDirectory {
        $dir = Join-Path $script:root ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dir | Out-Null
        return $dir
    }

    function Write-AgText([string]$Path, [string]$Text) {
        [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding $false))
    }
}

AfterAll {
    Remove-Item -LiteralPath $script:root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Resolve-AppGoogleTarget' {

    BeforeAll {
        function Resolve-Ag([hashtable]$Change = @{}) {
            $vars = @{
                DEPLOY_SERVICE_ACCOUNT = 'deploy@my-project.iam.gserviceaccount.com'
                PLAY_PACKAGE_NAME      = 'com.example.app'
                PLAY_TRACK             = 'production'
            }
            foreach ($k in $Change.Keys) { $vars[$k] = $Change[$k] }
            InModuleScope macss-devops -Parameters @{ V = $vars } { param($V) Resolve-AppGoogleTarget -EnvVars $V -EnvFile '.env.production' }
        }
    }

    It 'lee cuenta, paquete y pista; el estado es completed y no hay notas por omisión' {
        $t = Resolve-Ag
        $t.ServiceAccount | Should -Be 'deploy@my-project.iam.gserviceaccount.com'
        $t.PackageName | Should -Be 'com.example.app'
        $t.Track | Should -Be 'production'
        $t.Status | Should -BeExactly 'completed'
        $t.NotesDir | Should -BeNullOrEmpty
    }

    It 'acepta draft, una pista con nombre propio y la carpeta de notas' {
        $t = Resolve-Ag @{ PLAY_TRACK = 'equipo interno'; PLAY_RELEASE_STATUS = 'draft'; PLAY_RELEASE_NOTES_DIR = 'store/notes' }
        $t.Track | Should -BeExactly 'equipo interno'
        $t.Status | Should -BeExactly 'draft'
        $t.NotesDir | Should -Be 'store/notes'
    }

    It 'falla nombrando la clave obligatoria que falta: <Key>' -ForEach @(
        @{ Key = 'DEPLOY_SERVICE_ACCOUNT' }, @{ Key = 'PLAY_PACKAGE_NAME' }, @{ Key = 'PLAY_TRACK' }
    ) {
        { Resolve-Ag @{ $Key = '  ' } } | Should -Throw "*'.env.production' no define $Key*"
    }

    It 'rechaza el estado <Status>: solo completed o draft' -ForEach @(
        @{ Status = 'inProgress' }, @{ Status = 'halted' }, @{ Status = 'Completed' }
    ) {
        { Resolve-Ag @{ PLAY_RELEASE_STATUS = $Status } } | Should -Throw '*PLAY_RELEASE_STATUS*completed*draft*'
    }

    It 'rechaza un nombre de paquete mal formado' {
        { Resolve-Ag @{ PLAY_PACKAGE_NAME = 'https://play.google.com/com.example.app' } } | Should -Throw '*PLAY_PACKAGE_NAME*'
    }
}

Describe 'Get-AppGoogleLocalVersion' {

    BeforeAll {
        function Read-AgVersion([string]$Pubspec) {
            $dir = New-AgDirectory
            if ($Pubspec) { Write-AgText (Join-Path $dir 'pubspec.yaml') $Pubspec }
            InModuleScope macss-devops -Parameters @{ D = $dir } { param($D) Get-AppGoogleLocalVersion -Path $D }
        }
    }

    It 'separa el nombre y el número de compilación (<Line>)' -ForEach @(
        @{ Line = 'version: 1.4.2+37' }, @{ Line = 'version: "1.4.2+37"  # nota' }
    ) {
        $v = Read-AgVersion "name: my_app`n$Line`n"
        $v.Name | Should -Be '1.4.2'
        $v.Code | Should -Be 37
    }

    It 'falla sin número de compilación válido (<Line>)' -ForEach @(
        @{ Line = 'version: 1.4.2' }, @{ Line = 'version: 1.4.2+beta' }, @{ Line = 'version: 1.4.2+0' }
        @{ Line = 'version: 1.4.2+99999999999999999999' }
    ) {
        { Read-AgVersion "name: my_app`n$Line`n" } | Should -Throw '*pubspec.yaml*número de compilación*'
    }

    It 'falla sin pubspec.yaml y dice desde dónde se ejecuta' {
        { Read-AgVersion '' } | Should -Throw '*pubspec.yaml*carpeta del proyecto*'
    }
}

Describe 'Get-AppGoogleBundle' {

    BeforeAll {
        function Read-AgBundle([string]$Path) {
            InModuleScope macss-devops -Parameters @{ P = $Path } { param($P) Get-AppGoogleBundle -Path $P }
        }
    }

    It 'da ruta, tamaño y SHA-256 en minúsculas' {
        $file = Join-Path (New-AgDirectory) 'app-release.aab'
        [IO.File]::WriteAllBytes($file, [byte[]](0x50, 0x4B, 0x03, 0x04, 1, 2, 3))
        $b = Read-AgBundle $file
        $b.Path | Should -Be $file
        $b.Size | Should -Be 7
        $b.Sha256 | Should -BeExactly (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
    }

    It 'falla si el archivo no existe' {
        { Read-AgBundle (Join-Path $script:root 'no-existe.aab') } | Should -Throw '*No se encontró*no-existe.aab*no compila*'
    }

    It 'falla si no es un .aab' {
        $file = Join-Path (New-AgDirectory) 'app-release.apk'
        [IO.File]::WriteAllBytes($file, [byte[]](0x50, 0x4B, 0x03, 0x04))
        { Read-AgBundle $file } | Should -Throw '*.aab*'
    }

    It 'falla si el contenido no es un paquete (vacío o descargado a medias)' {
        $file = Join-Path (New-AgDirectory) 'app-release.aab'
        Write-AgText $file 'no soy un zip'
        { Read-AgBundle $file } | Should -Throw '*no es un Android App Bundle*'
    }
}

Describe 'Read-AppGoogleReleaseNotes' {

    BeforeAll {
        function Read-AgNotes([string]$Dir) {
            InModuleScope macss-devops -Parameters @{ D = $Dir } { param($D) Read-AppGoogleReleaseNotes -Path $D }
        }
    }

    It 'sin carpeta no hay notas' {
        @(Read-AgNotes '').Count | Should -Be 0
    }

    It 'lee un archivo por idioma, en UTF-8, sin espacios al final y con saltos LF' {
        $dir = New-AgDirectory
        Write-AgText (Join-Path $dir 'es-419.txt') "Corrección de errores.`r`nMás rápido.`r`n"
        Write-AgText (Join-Path $dir 'en-US.txt') 'Bug fixes.'
        Write-AgText (Join-Path $dir 'LEEME.md') 'no es una nota'
        $notes = @(Read-AgNotes $dir)
        $notes.Count | Should -Be 2
        $notes[0].Language | Should -BeExactly 'en-US'
        $notes[1].Language | Should -BeExactly 'es-419'
        $notes[1].Text | Should -BeExactly "Corrección de errores.`nMás rápido."
    }

    It 'acepta 500 caracteres y cuenta un emoji como uno' {
        $dir = New-AgDirectory
        Write-AgText (Join-Path $dir 'es-419.txt') (('a' * 499) + [char]::ConvertFromUtf32(0x1F680))
        @(Read-AgNotes $dir)[0].Length | Should -Be 500
    }

    It 'falla con todos los archivos que pasan de 500 caracteres' {
        $dir = New-AgDirectory
        Write-AgText (Join-Path $dir 'es-419.txt') ('a' * 501)
        Write-AgText (Join-Path $dir 'en-US.txt') ('b' * 620)
        { Read-AgNotes $dir } | Should -Throw '*en-US.txt*620*es-419.txt*501*'
    }

    It 'falla si la carpeta no existe, no tiene notas, hay una vacía o el nombre no es un idioma' {
        { Read-AgNotes (Join-Path $script:root 'no-existe') } | Should -Throw '*PLAY_RELEASE_NOTES_DIR*no existe*'
        { Read-AgNotes (New-AgDirectory) } | Should -Throw '*ningún archivo*.txt*'
        $empty = New-AgDirectory; Write-AgText (Join-Path $empty 'es-419.txt') "`n"
        { Read-AgNotes $empty } | Should -Throw '*es-419.txt*vacío*'
        $bad = New-AgDirectory; Write-AgText (Join-Path $bad 'notas_finales.txt') 'x'
        { Read-AgNotes $bad } | Should -Throw '*notas_finales.txt*BCP 47*'
    }

    It 'falla si el archivo no está en UTF-8, en vez de enviar acentos rotos' {
        $dir = New-AgDirectory
        [IO.File]::WriteAllBytes((Join-Path $dir 'es-419.txt'), [byte[]](0x61, 0xF3, 0x6E))
        { Read-AgNotes $dir } | Should -Throw '*es-419.txt*UTF-8*'
    }
}
