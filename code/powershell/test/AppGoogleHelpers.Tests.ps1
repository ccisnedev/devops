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

Describe 'Get-AppGoogleAccessToken' {

    BeforeAll {
        function Get-AgToken {
            InModuleScope macss-devops { Get-AppGoogleAccessToken -ServiceAccount 'deploy@my-project.iam.gserviceaccount.com' }
        }
    }

    It 'pide el token suplantando la cuenta, solo con el alcance androidpublisher' {
        Mock -ModuleName macss-devops Invoke-CloudRunGcloud { [pscustomobject]@{ Output = @('tok-123 '); ExitCode = 0; Error = '' } }
        Get-AgToken | Should -Be 'tok-123'
        Should -Invoke -ModuleName macss-devops Invoke-CloudRunGcloud -Times 1 -Exactly -ParameterFilter {
            $Target.ServiceAccount -eq 'deploy@my-project.iam.gserviceaccount.com' -and $NoProject -and
            ($Arguments -join ' ') -eq 'auth print-access-token --scopes=https://www.googleapis.com/auth/androidpublisher'
        }
    }

    It 'si gcloud falla, dice qué permiso revisar y conserva el detalle' {
        Mock -ModuleName macss-devops Invoke-CloudRunGcloud { [pscustomobject]@{ Output = @(); ExitCode = 1; Error = 'PERMISSION_DENIED: getAccessToken' } }
        { Get-AgToken } | Should -Throw '*DEPLOY_SERVICE_ACCOUNT*roles/iam.serviceAccountTokenCreator*getAccessToken*'
    }
}

Describe 'Invoke-AppGoogleApi' {

    BeforeAll {
        $script:edit = @{ Package = 'com.example.app'; Token = 'tok-que-no-se-imprime' }
        function Invoke-AgApi([hashtable]$Params) {
            InModuleScope macss-devops -Parameters @{ S = $script:edit; P = $Params } { param($S, $P) Invoke-AppGoogleApi -Session $S @P }
        }
        function New-AgError([int]$Code, [string]$Status, [string]$Message, $Details) {
            $e = @{ error = @{ code = $Code; message = $Message; status = $Status } }
            if ($Details) { $e.error.details = @($Details) }
            return ($e | ConvertTo-Json -Depth 8)
        }
        function Get-AgFailure([int]$Code, [string]$Content) {
            $script:reply = @{ StatusCode = $Code; Content = $Content; Headers = @{} }
            Mock -ModuleName macss-devops Invoke-AppGoogleHttp { $script:reply }
            try { Invoke-AgApi @{ Method = 'POST'; Path = 'edits'; Action = 'abrir una edición' } }
            catch { return $_.Exception.Message }
            throw 'No falló.'
        }
    }

    It 'llama a la app del env file, con el token en la cabecera y el cuerpo en JSON UTF-8' {
        Mock -ModuleName macss-devops Invoke-AppGoogleHttp { @{ StatusCode = 200; Content = '{"id":"e1"}'; Headers = @{} } }
        (Invoke-AgApi @{ Method = 'PUT'; Path = 'edits/e1/tracks/beta'; Body = @{ text = 'más' }; Action = 'x' }).id | Should -Be 'e1'
        Should -Invoke -ModuleName macss-devops Invoke-AppGoogleHttp -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'PUT' -and
            $Uri -eq 'https://androidpublisher.googleapis.com/androidpublisher/v3/applications/com.example.app/edits/e1/tracks/beta' -and
            $Headers.Authorization -eq 'Bearer tok-que-no-se-imprime' -and $ContentType -like 'application/json*' -and
            ([Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json).text -eq 'más'
        }
    }

    It 'API deshabilitada: dice qué habilitar y en qué proyecto' {
        $m = Get-AgFailure 403 (New-AgError 403 'PERMISSION_DENIED' 'Google Play Android Developer API has not been used in project 123456789012 before or it is disabled.' @{
                '@type' = 'type.googleapis.com/google.rpc.ErrorInfo'; reason = 'SERVICE_DISABLED'; domain = 'googleapis.com'
                metadata = @{ service = 'androidpublisher.googleapis.com'; consumer = 'projects/123456789012' } })
        $m | Should -BeLike '*no está habilitada*gcloud services enable androidpublisher.googleapis.com --project=123456789012*'
        $m | Should -BeLike '*abrir una edición*HTTP 403*'
    }

    It 'cuenta sin acceso a la app: dice dónde invitarla' {
        Get-AgFailure 403 (New-AgError 403 'PERMISSION_DENIED' 'The caller does not have permission') |
            Should -BeLike '*DEPLOY_SERVICE_ACCOUNT*com.example.app*Play Console*Usuarios y permisos*The caller does not have permission*'
    }

    It 'paquete inexistente: revisa PLAY_PACKAGE_NAME y recuerda la primera subida manual' {
        Get-AgFailure 404 (New-AgError 404 'NOT_FOUND' 'Package not found: com.example.app.') |
            Should -BeLike '*com.example.app*PLAY_PACKAGE_NAME*primer paquete*Play Console*'
    }

    It 'app nunca publicada con estado completed: pide draft' {
        Get-AgFailure 400 (New-AgError 400 'INVALID_ARGUMENT' 'Only releases with status draft may be created on draft app.') |
            Should -BeLike '*nunca se ha publicado*PLAY_RELEASE_STATUS=draft*'
    }

    It 'cambios en revisión: no los cancela y dice qué hacer' {
        Get-AgFailure 400 (New-AgError 400 'FAILED_PRECONDITION' 'You already have changes in review.' @{
                '@type' = 'type.googleapis.com/google.rpc.ErrorInfo'; reason = 'CHANGES_ALREADY_IN_REVIEW'; domain = 'googleapis.com' }) |
            Should -BeLike '*cambios en revisión*no cancela esa revisión*Descripción general de la publicación*'
    }

    It 'cambios que Google no envía solos a revisión: remite a Play Console' {
        Get-AgFailure 400 (New-AgError 400 'INVALID_ARGUMENT' 'Changes cannot be sent for review automatically. Please set the query parameter changesNotSentForReview to true.') |
            Should -BeLike '*Play Console*a mano*'
    }

    It 'código de versión ya usado: pide subir el número de compilación' {
        Get-AgFailure 403 (New-AgError 403 'PERMISSION_DENIED' 'Version code 37 has already been used.') |
            Should -BeLike '*código de versión*pubspec.yaml*'
    }

    It 'token rechazado, sin respuesta y otro error: conserva lo que dijo Google' {
        Get-AgFailure 401 (New-AgError 401 'UNAUTHENTICATED' 'Invalid credentials') | Should -BeLike '*token*HTTP 401*'
        Get-AgFailure 0 'No such host is known' | Should -BeLike '*No hubo respuesta*No such host is known*'
        Get-AgFailure 500 '<html>Backend Error</html>' | Should -BeLike '*abrir una edición*HTTP 500*Backend Error*'
    }

    It 'ningún error incluye el token' {
        Get-AgFailure 403 (New-AgError 403 'PERMISSION_DENIED' 'x') | Should -Not -BeLike '*tok-que-no-se-imprime*'
    }
}

Describe 'Format-AppGoogleReleases' {

    It "nombre '<Name>' y códigos <Codes>: <Expected>" -ForEach @(
        @{ Name = '39 (1.21.0)'; Codes = @(39); Expected = '39 (1.21.0) completed' }
        @{ Name = '1.4.1'; Codes = @(36); Expected = '1.4.1 (36) completed' }
        @{ Name = '1.39.0'; Codes = @(39); Expected = '1.39.0 (39) completed' }
        @{ Name = '139 (1.21.0)'; Codes = @(39); Expected = '139 (1.21.0) (39) completed' }
        @{ Name = '39 (1.21.0)'; Codes = @(39, 40); Expected = '39 (1.21.0) (39, 40) completed' }
        @{ Name = ''; Codes = @(40); Expected = '(40) completed' }
    ) {
        InModuleScope macss-devops -Parameters @{ N = $Name; C = $Codes } { param($N, $C)
            Format-AppGoogleReleases -Releases @(@{ Name = $N; Status = 'completed'; Codes = $C; Fraction = $null }) } | Should -BeExactly $Expected
    }
}

Describe 'ConvertFrom-AppGoogleTracks y Get-AppGoogleDecision' {

    BeforeAll {
        $script:json = '{"kind":"androidpublisher#tracksListResponse","tracks":[
            {"track":"production","releases":[{"name":"1.4.1","versionCodes":["36"],"status":"completed"},{"name":"1.4.0","versionCodes":["35"],"status":"halted"}]},
            {"track":"beta","releases":[{"versionCodes":["37"],"status":"inProgress","userFraction":0.1}]},
            {"track":"internal"}]}'
        function Read-AgTracks {
            InModuleScope macss-devops -Parameters @{ J = $script:json } { param($J) ConvertFrom-AppGoogleTracks -Response ($J | ConvertFrom-Json) }
        }
        function Get-AgDecision([string]$Track, [int]$Code, [string]$Status = 'completed') {
            InModuleScope macss-devops -Parameters @{ L = @(Read-AgTracks); T = $Track; C = $Code; S = $Status } { param($L, $T, $C, $S)
                Get-AppGoogleDecision -Tracks $L -Track $T -VersionCode $C -Status $S }
        }
    }

    It 'lee las pistas, también las vacías' {
        $t = @(Read-AgTracks)
        @($t | ForEach-Object { $_.Name }) | Should -Be @('production', 'beta', 'internal')
        @($t[0].Releases).Count | Should -Be 2
        $t[0].Releases[0].Codes | Should -Be @(36)
        @($t[2].Releases).Count | Should -Be 0
    }

    It 'una respuesta sin pistas no falla' {
        @(InModuleScope macss-devops { ConvertFrom-AppGoogleTracks -Response ('{}' | ConvertFrom-Json) }).Count | Should -Be 0
    }

    It 'versión nueva: publicar' {
        (Get-AgDecision 'production' 38).Action | Should -Be 'publicar'
        (Get-AgDecision 'internal' 38).Action | Should -Be 'publicar'
    }

    It 'la pista ya tiene el código: nada' {
        $d = Get-AgDecision 'production' 36
        $d.Action | Should -Be 'nada'
        $d.Reason | Should -BeLike "*'production'*36*completed*"
        $d.Reason | Should -Not -BeLike '*PLAY_RELEASE_STATUS*'
    }

    It 'la pista tiene el código con otro estado: nada, y lo dice' {
        $d = Get-AgDecision 'production' 35
        $d.Action | Should -Be 'nada'
        $d.Reason | Should -BeLike '*halted*PLAY_RELEASE_STATUS*completed*Play Console*'
    }

    It 'el código está en otra pista: detener y decir en cuál' {
        $d = Get-AgDecision 'production' 37
        $d.Action | Should -Be 'detener'
        $d.Reason | Should -BeLike "*37*'beta'*inProgress*"
    }

    It 'la pista ya tiene un código mayor (<Track>, <Higher> <Status>): detener y nombrar los dos' -ForEach @(
        @{ Track = 'production'; Higher = 36; Status = 'completed' }, @{ Track = 'beta'; Higher = 37; Status = 'inProgress' }
    ) {
        $d = Get-AgDecision $Track 34
        $d.Action | Should -Be 'detener'
        $d.Reason | Should -BeLike "*'$Track'*$Higher ($Status)*mayor*34*pubspec.yaml*"
    }

    It 'un código mayor en otra pista no detiene' {
        (Get-AgDecision 'internal' 34).Action | Should -Be 'publicar'
    }

    It 'un código menor que además está en otra pista: explica el retroceso' {
        (Get-AgDecision 'beta' 36).Reason | Should -BeLike "*37 (inProgress)*mayor*36*"
    }

    It 'la pista no existe en la app: detener y listar las que hay' {
        $d = Get-AgDecision 'qa' 38
        $d.Action | Should -Be 'detener'
        $d.Reason | Should -BeLike "*'qa'*production, beta, internal*"
    }
}

Describe 'Send-AppGoogleBundle' {

    BeforeAll {
        # Servidor simulado del protocolo de subida reanudable. $script:faults da respuestas
        # forzadas por número de petición; el resto acepta los bytes en orden.
        function Set-AgUpload([hashtable]$Faults = @{}) {
            $script:up = @{ Requests = @(); Stored = (New-Object System.IO.MemoryStream); Faults = $Faults; Count = 0; Store = $null }
            Mock -ModuleName macss-devops Start-Sleep {}
            Mock -ModuleName macss-devops Write-Host {}
            Mock -ModuleName macss-devops Invoke-AppGoogleHttp {
                $script:up.Requests += , @{ Method = $Method; Uri = $Uri; Headers = $Headers; Length = $(if ($Body) { $Body.Length } else { 0 }); ContentType = $ContentType }
                if ($Method -eq 'POST') { return @{ StatusCode = 200; Content = ''; Headers = @{ Location = 'https://upload.test/session?upload_id=abc' } } }
                $script:up.Count++
                $fault = $script:up.Faults[$script:up.Count]
                if ($fault -and -not $fault.StoreFirst) { return @{ StatusCode = $fault.Code; Content = "$($fault.Content)"; Headers = @{} } }
                $m = [regex]::Match($Headers['Content-Range'], '^bytes (\d+)-(\d+)/(\d+)$')
                if ($m.Success) {
                    [long]$m.Groups[1].Value | Should -Be $script:up.Stored.Length
                    $n = if ($fault) { $fault.StoreFirst } else { $Body.Length }
                    $script:up.Stored.Write($Body, 0, $n)
                    if ($fault -and $fault.Code) { return @{ StatusCode = $fault.Code; Content = ''; Headers = @{ Range = "bytes=0-$($script:up.Stored.Length - 1)" } } }
                    $total = [long]$m.Groups[3].Value
                }
                else { $total = [long]($Headers['Content-Range'] -replace '^bytes \*/', '') }
                if ($script:up.Stored.Length -eq $total) { return @{ StatusCode = 200; Content = '{"versionCode":37,"sha256":"aa"}'; Headers = @{} } }
                $h = @{}
                if ($script:up.Stored.Length) { $h['Range'] = "bytes=0-$($script:up.Stored.Length - 1)" }
                return @{ StatusCode = 308; Content = ''; Headers = $h }
            }
        }
        function Send-Ag {
            InModuleScope macss-devops -Parameters @{ F = $script:file } { param($F)
                Send-AppGoogleBundle -Session @{ Package = 'com.example.app'; Token = 'tok' } -EditId 'e1' -ChunkSize 262144 `
                    -Bundle @{ Path = $F; Size = (Get-Item -LiteralPath $F).Length; Sha256 = 'aa' }
            }
        }
        function Test-AgStored {
            $sha = [Security.Cryptography.SHA256]::Create()
            $hash = [BitConverter]::ToString($sha.ComputeHash($script:up.Stored.ToArray())) -replace '-', ''
            $hash | Should -Be (Get-FileHash -LiteralPath $script:file -Algorithm SHA256).Hash
        }
        $script:file = Join-Path (New-AgDirectory) 'app.aab'
        $bytes = New-Object byte[] 600000
        (New-Object System.Random 7).NextBytes($bytes)
        [IO.File]::WriteAllBytes($script:file, $bytes)
    }

    It 'abre una sesión reanudable en el URI de subida y envía el archivo por partes' {
        Set-AgUpload
        (Send-Ag).versionCode | Should -Be 37
        $first = $script:up.Requests[0]
        $first.Uri | Should -Be 'https://androidpublisher.googleapis.com/upload/androidpublisher/v3/applications/com.example.app/edits/e1/bundles?uploadType=resumable'
        $first.Headers['X-Upload-Content-Type'] | Should -Be 'application/octet-stream'
        $first.Headers['X-Upload-Content-Length'] | Should -Be '600000'
        $first.Length | Should -Be 0
        @($script:up.Requests | Select-Object -Skip 1 | ForEach-Object { $_.Headers['Content-Range'] }) | Should -Be @(
            'bytes 0-262143/600000', 'bytes 262144-524287/600000', 'bytes 524288-599999/600000')
        @($script:up.Requests | Select-Object -Skip 1 | ForEach-Object { $_.Uri }) | Should -Not -Contain $first.Uri
        Test-AgStored
    }

    It 'si se corta (<Name>), pregunta cuánto llegó y sigue desde ahí' -ForEach @(
        @{ Name = 'sin respuesta'; Fault = @{ Code = 0 } }
        @{ Name = 'HTTP 503'; Fault = @{ Code = 503 } }
        @{ Name = 'corte con parte guardada'; Fault = @{ Code = 503; StoreFirst = 262144 } }
    ) {
        Set-AgUpload @{ 2 = $Fault }
        (Send-Ag).versionCode | Should -Be 37
        $script:up.Requests[3].Headers['Content-Range'] | Should -Be 'bytes */600000'
        $script:up.Requests[3].Length | Should -Be 0
        Test-AgStored
    }

    It 'si el servidor guardó menos de lo enviado, continúa desde lo que guardó' {
        Set-AgUpload @{ 1 = @{ StoreFirst = 100000 } }
        (Send-Ag).versionCode | Should -Be 37
        $script:up.Requests[2].Headers['Content-Range'] | Should -BeLike 'bytes 100000-*'
        Test-AgStored
    }

    It 'si la última respuesta se pierde, la consulta de estado devuelve el paquete' {
        Set-AgUpload @{ 3 = @{ Code = 0; StoreFirst = 75712 } }
        (Send-Ag).versionCode | Should -Be 37
        Test-AgStored
    }

    It 'si el servidor dice que lo guardó todo pero no termina, consulta el estado y no envía partes vacías' {
        Set-AgUpload @{ 3 = @{ Code = 308; StoreFirst = 75712 } }
        (Send-Ag).versionCode | Should -Be 37
        $script:up.Requests[-1].Headers['Content-Range'] | Should -Be 'bytes */600000'
    }

    It 'se rinde tras varios cortes seguidos, sin reintentar para siempre' {
        $faults = @{}; 1..50 | ForEach-Object { $faults[$_] = @{ Code = 503 } }
        Set-AgUpload $faults
        { Send-Ag } | Should -Throw '*subir el paquete*503*'
        $script:up.Count | Should -BeLessThan 15
    }

    It 'un rechazo (4xx) no se reintenta y explica la causa' {
        Set-AgUpload @{ 1 = @{ Code = 403; Content = '{"error":{"code":403,"message":"Version code 37 has already been used."}}' } }
        { Send-Ag } | Should -Throw '*código de versión*pubspec.yaml*'
        $script:up.Count | Should -Be 1
    }

    It 'sin cabecera Location falla en vez de seguir' {
        Mock -ModuleName macss-devops Invoke-AppGoogleHttp { @{ StatusCode = 200; Content = ''; Headers = @{} } }
        { Send-Ag } | Should -Throw '*sesión de subida*'
    }
}
