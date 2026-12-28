# Publish-AppGoogle.Tests.ps1
# ADR 0028: el flujo de -Plan y -Apply contra un Google Play simulado. gcloud y HTTP están
# simulados: ninguna prueba usa la red. El simulador tiene ediciones, pistas y subida como la
# API: lo que cambia una edición no se ve en la app hasta confirmarla.

BeforeAll {
    Get-Module 'macss-devops' -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force

    $script:account = 'deploy@my-project.iam.gserviceaccount.com'
    $script:root = Join-Path ([IO.Path]::GetTempPath()) ("ag-flow-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $script:root | Out-Null

    function Write-AgText([string]$Path, [string]$Text) {
        [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding $false))
    }

    function New-AgProject {
        param([string]$Track = 'production', [string[]]$Extra = @('PLAY_RELEASE_NOTES_DIR=notes'), [string]$Notes = 'Corrección de errores.')
        $dir = Join-Path $script:root ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $dir 'notes') -Force | Out-Null
        Write-AgText (Join-Path $dir 'pubspec.yaml') "name: my_app`nversion: 1.4.2+37`n"
        Write-AgText (Join-Path $dir 'notes/es-419.txt') $Notes
        [IO.File]::WriteAllBytes((Join-Path $dir 'app-release.aab'), [byte[]](0x50, 0x4B, 3, 4, 5, 6))
        Write-AgText (Join-Path $dir '.env.production') ((@(
                    "DEPLOY_SERVICE_ACCOUNT=$($script:account)", 'PLAY_PACKAGE_NAME=com.example.app', "PLAY_TRACK=$Track") + $Extra) -join "`n")
        $script:sha = (Get-FileHash -LiteralPath (Join-Path $dir 'app-release.aab') -Algorithm SHA256).Hash.ToLowerInvariant()
        return $dir
    }

    function New-AgRelease([int]$Code, [string]$Status = 'completed', [string]$Name = '') {
        $r = @{ versionCodes = @("$Code"); status = $Status }
        if ($Name) { $r.name = $Name }
        return $r
    }

    function New-AgReply([int]$Code, $Content = '', [hashtable]$Headers = @{}) {
        if ($Content -isnot [string]) { $Content = $Content | ConvertTo-Json -Depth 10 }
        return @{ StatusCode = $Code; Content = $Content; Headers = $Headers }
    }

    function New-AgErrorReply([int]$Code, [string]$Message) {
        return (New-AgReply $Code @{ error = @{ code = $Code; message = $Message } })
    }

    # Google Play simulado. Faults: patrón de "MÉTODO ruta" -> respuesta forzada.
    function Set-AgPlay {
        param([bool]$Interactive = $false)
        $script:play = @{
            Live = [ordered]@{
                production = @(New-AgRelease 36 'completed' '1.4.1')
                beta       = @()
                internal   = @(New-AgRelease 35 'completed' '1.4.0')
            }
            Bundles = @(@{ versionCode = 35; sha256 = 'aa' * 32 }, @{ versionCode = 36; sha256 = 'bb' * 32 })
            Edits = @{}; Opened = 0; Calls = @(); Tokens = @(); Uploads = 0; Commits = 0; Track = $null
            Faults = @{}; UploadCode = 37; UploadSha = $null; IgnoreCommit = $false; OnInsert = $null
            Output = (New-Object System.Collections.Generic.List[string]); TokenCount = 0; Interactive = $Interactive; Answer = 'n'
        }
        Mock -ModuleName macss-devops Find-MacssTool { $true }
        Mock -ModuleName macss-devops Start-Sleep {}
        Mock -ModuleName macss-devops Test-MacssInteractive { $script:play.Interactive }
        Mock -ModuleName macss-devops Read-Host { $script:play.Answer }
        Mock -ModuleName macss-devops Write-Host { $script:play.Output.Add("$Object") }
        Mock -ModuleName macss-devops Write-Warning { $script:play.Output.Add("$Message") }
        Mock -ModuleName macss-devops Invoke-CloudRunGcloud {
            $script:play.TokenCount++
            [pscustomobject]@{ Output = @("tok-secreto-$($script:play.TokenCount)"); ExitCode = 0; Error = '' }
        }
        Mock -ModuleName macss-devops Invoke-AppGoogleHttp {
            $p = $script:play
            $call = "$Method " + ($Uri -replace '^https://androidpublisher\.googleapis\.com(/upload)?/androidpublisher/v3/applications/com\.example\.app/', '$1:')
            $p.Calls += $call
            $p.Tokens += "$($Headers.Authorization)"
            foreach ($pattern in $p.Faults.Keys) { if ($call -match $pattern) { return $p.Faults[$pattern] } }

            if ($call -eq 'POST :edits') {
                $p.Opened++
                if ($p.OnInsert) { & $p.OnInsert $p }
                $id = "e$($p.Opened)"
                $copy = [ordered]@{}
                foreach ($t in $p.Live.Keys) { $copy[$t] = @($p.Live[$t]) }
                $p.Edits[$id] = $copy
                return New-AgReply 200 @{ id = $id }
            }
            if ($call -match '^POST /upload:edits/(\w+)/bundles') { return New-AgReply 200 '' @{ Location = 'https://upload.test/session' } }
            if ($Uri -eq 'https://upload.test/session') {
                $p.Uploads++
                $sha = if ($p.UploadSha) { $p.UploadSha } else { $script:sha }
                return New-AgReply 200 @{ versionCode = $p.UploadCode; sha256 = $sha }
            }
            if ($call -notmatch '^\w+ :edits/(\w+)' -or -not $p.Edits.ContainsKey($Matches[1])) { return New-AgErrorReply 400 'This Edit has been deleted.' }
            $id = $Matches[1]
            $edit = $p.Edits[$id]
            switch -Regex ($call) {
                '^DELETE ' { $p.Edits.Remove($id); return New-AgReply 204 }
                '^GET .*/tracks$' {
                    return New-AgReply 200 @{ tracks = @(foreach ($t in $edit.Keys) { if ($edit[$t].Count) { @{ track = $t; releases = @($edit[$t]) } } else { @{ track = $t } } }) }
                }
                '^GET .*/bundles$' { return New-AgReply 200 @{ bundles = @($p.Bundles) } }
                '^PUT .*/tracks/(.+)$' {
                    $name = [uri]::UnescapeDataString($Matches[1])
                    $p.Track = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
                    $edit[$name] = @($p.Track.releases)
                    return New-AgReply 200 @{ track = $name }
                }
                ':commit' {
                    if (-not $p.IgnoreCommit) { $p.Commits++; $p.Live = $edit }
                    $p.Edits.Remove($id)
                    return New-AgReply 200 @{ id = $id }
                }
            }
            return New-AgErrorReply 404 "Sin simular: $call"
        }
    }

    function Invoke-Ag {
        param([string]$Dir, [string]$Mode, [switch]$Ask, [string]$EnvFile = '.env.production', [string]$Bundle = 'app-release.aab')
        $params = @{ $Mode = $true; EnvFile = $EnvFile; Bundle = $Bundle }
        if ($Mode -eq 'Apply' -and -not $Ask) { $params.AutoApprove = $true }
        Push-Location $Dir
        try { Publish-AppGoogle @params }
        finally { Pop-Location }
    }

    function Get-AgText { $script:play.Output -join "`n" }

    # Nada subido ni confirmado, y ninguna edición abierta.
    function Test-AgUntouched {
        $script:play.Commits | Should -Be 0
        $script:play.Edits.Count | Should -Be 0
        $script:play.Live['production'][0].versionCodes | Should -Be @('36')
    }
}

AfterAll {
    Remove-Item -LiteralPath $script:root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Publish-AppGoogle -Plan' {

    BeforeEach { Set-AgPlay }

    It 'muestra versión, paquete, pistas y notas; solo lee y descarta la edición' {
        $dir = New-AgProject
        Invoke-Ag $dir 'Plan'
        $text = Get-AgText
        $text | Should -BeLike '*com.example.app*'
        $text | Should -BeLike "*'production'*"
        $text | Should -BeLike '*1.4.2 (37)*'
        $text | Should -BeLike "*$(Join-Path $dir 'app-release.aab')*"
        $text | Should -BeLike "*$($script:sha)*"
        $text | Should -BeLike '*production*1.4.1 (36) completed*'
        $text | Should -BeLike '*beta*(vacía)*'
        $text | Should -BeLike '*es-419 (22/500)*Corrección de errores.*'
        $text | Should -BeLike '*Hay cambios por publicar*'
        $script:play.Calls | Should -Be @('POST :edits', 'GET :edits/e1/tracks', 'GET :edits/e1/bundles', 'DELETE :edits/e1')
        Test-AgUntouched
    }

    It 'muestra el nombre que tendrá la versión en Play Console, como los creados a mano' {
        Invoke-Ag (New-AgProject) 'Plan'
        Get-AgText | Should -BeLike '*Nombre:*37 (1.4.2)*Play Console*'
    }

    It 'no imprime el token ni la cuenta' {
        Invoke-Ag (New-AgProject) 'Plan'
        Get-AgText | Should -Not -BeLike '*tok-secreto*'
        Get-AgText | Should -Not -BeLike "*$($script:account)*"
    }

    It 'con completed avisa que Google publica al aprobar si no hay publicación administrada' {
        Invoke-Ag (New-AgProject) 'Plan'
        Get-AgText | Should -BeLike '*publicación administrada*'
    }

    It 'con draft dice que queda como borrador' {
        Invoke-Ag (New-AgProject -Extra 'PLAY_RELEASE_STATUS=draft') 'Plan'
        Get-AgText | Should -BeLike '*borrador*'
        Get-AgText | Should -BeLike '*Notas:*(ninguna)*'
    }

    It 'si la pista ya tiene la versión, dice sin cambios' {
        $script:play.Live['production'] = @(New-AgRelease 37)
        Invoke-Ag (New-AgProject) 'Plan'
        Get-AgText | Should -BeLike '*Sin cambios*37*'
        Get-AgText | Should -Not -BeLike '*Hay cambios por publicar*'
    }

    It 'si la versión está en otra pista, informa que -Apply se detendría, sin fallar' {
        $script:play.Live['beta'] = @(New-AgRelease 37)
        { Invoke-Ag (New-AgProject) 'Plan' } | Should -Not -Throw
        Get-AgText | Should -BeLike "*-Apply se detendría*'beta'*"
    }

    It 'si la pista ya tiene un código mayor (<Status>), informa que -Apply se detendría' -ForEach @(@{ Status = 'completed' }, @{ Status = 'draft' }) {
        $script:play.Live['production'] = @(New-AgRelease 39 $Status)
        { Invoke-Ag (New-AgProject) 'Plan' } | Should -Not -Throw
        Get-AgText | Should -BeLike "*-Apply se detendría*'production'*39 ($Status)*37*"
        Get-AgText | Should -Not -BeLike '*Hay cambios por publicar*'
    }

    It 'si Google Play no tiene el código, no habla de reutilizar' {
        Invoke-Ag (New-AgProject) 'Plan'
        Get-AgText | Should -Not -BeLike '*Google Play ya tiene*'
    }

    It 'si Google Play ya tiene el paquete y no está en ninguna pista, sigue y lo dice (<Case>)' -ForEach @(
        @{ Case = 'mismo archivo'; Sha = 'local'; Text = '*Google Play ya tiene este mismo paquete*37*se reutiliza*' }
        @{ Case = 'otro archivo'; Sha = 'cc' * 32; Text = '*Google Play ya tiene otro archivo*37*pubspec.yaml*' }
        @{ Case = 'sin SHA-256'; Sha = ''; Text = '*Google Play ya tiene un paquete*37*se reutiliza si el archivo es idéntico*' }
    ) {
        $dir = New-AgProject
        $script:play.Bundles += @{ versionCode = 37; sha256 = $(if ($Sha -eq 'local') { $script:sha } else { $Sha }) }
        Invoke-Ag $dir 'Plan'
        Get-AgText | Should -BeLike $Text
        Get-AgText | Should -BeLike '*Hay cambios por publicar*'
    }

    It 'si no puede listar los paquetes, lo dice y el plan sigue' {
        $script:play.Faults['^GET .*/bundles$'] = New-AgErrorReply 500 'Backend Error'
        { Invoke-Ag (New-AgProject) 'Plan' } | Should -Not -Throw
        Get-AgText | Should -BeLike '*No se pudo leer qué paquetes tiene Google Play*Backend Error*'
        Get-AgText | Should -BeLike '*Hay cambios por publicar*'
        $script:play.Edits.Count | Should -Be 0
    }

    It 'si la pista no existe, informa las que hay' {
        Invoke-Ag (New-AgProject -Track 'qa') 'Plan'
        Get-AgText | Should -BeLike "*-Apply se detendría*'qa'*production, beta, internal*"
    }

    It 'avisa si la pista tiene una versión <Status> que la publicación puede reemplazar' -ForEach @(
        @{ Status = 'inProgress' }, @{ Status = 'draft' }, @{ Status = 'halted' }
    ) {
        $script:play.Live['production'] = @((New-AgRelease 36), (New-AgRelease 34 $Status))
        Invoke-Ag (New-AgProject) 'Plan'
        Get-AgText | Should -BeLike "*reemplaza*34*$Status*"
    }

    It 'falla antes de llamar a Google: <Name>' -ForEach @(
        @{ Name = 'notas de más de 500 caracteres'; Project = @{ Notes = 'a' * 501 }; Call = @{}; Message = '*es-419.txt*501*' }
        @{ Name = 'falta el paquete'; Project = @{}; Call = @{ Bundle = 'otro.aab' }; Message = '*otro.aab*' }
        @{ Name = 'falta el env file'; Project = @{}; Call = @{ EnvFile = '.env.uat' }; Message = "*No se encontró '.env.uat'*" }
        @{ Name = 'estado no admitido'; Project = @{ Extra = 'PLAY_RELEASE_STATUS=inProgress' }; Call = @{}; Message = '*PLAY_RELEASE_STATUS*' }
    ) {
        $dir = New-AgProject @Project
        foreach ($mode in 'Plan', 'Apply') { { Invoke-Ag $dir $mode @Call } | Should -Throw $Message }
        $script:play.Calls.Count | Should -Be 0
        $script:play.TokenCount | Should -Be 0
    }

    It 'falla nombrando gcloud si no está instalado' {
        Mock -ModuleName macss-devops Find-MacssTool { $false }
        { Invoke-Ag (New-AgProject) 'Plan' } | Should -Throw '*Falta en el PATH: gcloud*'
        $script:play.TokenCount | Should -Be 0
    }

    It 'si leer las pistas falla, también descarta la edición' {
        $script:play.Faults['^GET .*/tracks$'] = New-AgErrorReply 403 'The caller does not have permission'
        { Invoke-Ag (New-AgProject) 'Plan' } | Should -Throw '*Usuarios y permisos*'
        $script:play.Edits.Count | Should -Be 0
    }
}

Describe 'Publish-AppGoogle -Apply' {

    BeforeEach { Set-AgPlay }

    It 'sube, asigna la pista, confirma y verifica, en ese orden' {
        Invoke-Ag (New-AgProject) 'Apply'
        $script:play.Calls | Should -Be @(
            'POST :edits', 'GET :edits/e1/tracks', 'GET :edits/e1/bundles', 'DELETE :edits/e1'
            'POST :edits', 'GET :edits/e2/tracks', 'POST /upload:edits/e2/bundles?uploadType=resumable', 'PUT https://upload.test/session'
            'PUT :edits/e2/tracks/production', 'POST :edits/e2:commit?changesInReviewBehavior=ERROR_IF_IN_REVIEW'
            'POST :edits', 'GET :edits/e3/tracks', 'DELETE :edits/e3')
        $r = @($script:play.Track.releases)
        $script:play.Track.track | Should -Be 'production'
        $r.Count | Should -Be 1
        $r[0].versionCodes | Should -Be @('37')
        $r[0].versionCodes[0] | Should -BeOfType [string]
        $r[0].name | Should -BeExactly '37 (1.4.2)'
        $r[0].status | Should -BeExactly 'completed'
        @($r[0].releaseNotes).Count | Should -Be 1
        $r[0].releaseNotes[0].language | Should -Be 'es-419'
        $r[0].releaseNotes[0].text | Should -Be 'Corrección de errores.'
        $script:play.Edits.Count | Should -Be 0
        Get-AgText | Should -BeLike "*Enviado y verificado: 1.4.2 (37) en la pista 'production' de com.example.app, estado completed*"
    }

    It 'con draft y sin notas envía un borrador sin releaseNotes' {
        Invoke-Ag (New-AgProject -Extra 'PLAY_RELEASE_STATUS=draft') 'Apply'
        $r = @($script:play.Track.releases)[0]
        $r.name | Should -BeExactly '37 (1.4.2)'
        $r.status | Should -BeExactly 'draft'
        $r.PSObject.Properties.Name | Should -Not -Contain 'releaseNotes'
        Get-AgText | Should -BeLike '*estado draft*'
    }

    It 'codifica el nombre de la pista en la ruta' {
        $script:play.Live['wear:mi pista'] = @()
        Invoke-Ag (New-AgProject -Track 'wear:mi pista') 'Apply'
        $script:play.Calls | Should -Contain 'PUT :edits/e2/tracks/wear%3Ami%20pista'
    }

    It 'renueva el token después de subir y nunca lo imprime' {
        Invoke-Ag (New-AgProject) 'Apply'
        $i = [array]::IndexOf($script:play.Calls, 'PUT https://upload.test/session')
        $script:play.Tokens[$i + 1] | Should -Not -Be $script:play.Tokens[$i]
        Get-AgText | Should -Not -BeLike '*tok-secreto*'
        Get-AgText | Should -Not -BeLike "*$($script:account)*"
    }

    It 'si la pista ya tiene la versión, termina con éxito sin subir' {
        $script:play.Live['production'] = @(New-AgRelease 37)
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Not -Throw
        $script:play.Uploads | Should -Be 0
        $script:play.Commits | Should -Be 0
        Get-AgText | Should -BeLike '*Sin cambios*'
    }

    It 'si la versión está en otra pista, se detiene y dice en cuál' {
        $script:play.Live['beta'] = @(New-AgRelease 37)
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Throw "*'beta'*"
        $script:play.Uploads | Should -Be 0
        Test-AgUntouched
    }

    It 'si la pista ya tiene un código mayor, falla sin abrir la transacción y nombra los dos códigos' {
        $script:play.Live['production'] = @(New-AgRelease 39)
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Throw "No se publicó nada:*'production'*39*37*"
        $script:play.Opened | Should -Be 1
        $script:play.Uploads | Should -Be 0
        $script:play.Commits | Should -Be 0
        $script:play.Edits.Count | Should -Be 0
    }

    It 'si aparece un código mayor después del plan, no sube' {
        $script:play.OnInsert = { param($p) if ($p.Opened -eq 2) { $p.Live['production'] = @(New-AgRelease 39) } }
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Throw '*cambió*39*37*'
        $script:play.Uploads | Should -Be 0
        $script:play.Commits | Should -Be 0
    }

    It 'sin terminal interactiva y sin -AutoApprove falla sin subir' {
        { Invoke-Ag (New-AgProject) 'Apply' -Ask } | Should -Throw '*-AutoApprove*'
        $script:play.Uploads | Should -Be 0
        Test-AgUntouched
    }

    It 'pide confirmación sin una edición abierta, y con un no cancela' {
        $script:play.Interactive = $true
        Mock -ModuleName macss-devops Read-Host { $script:play.Edits.Count | Should -Be 0; 'n' }
        Invoke-Ag (New-AgProject) 'Apply' -Ask
        Should -Invoke -ModuleName macss-devops Read-Host -Times 1 -Exactly
        Get-AgText | Should -BeLike '*Cancelado*'
        $script:play.Uploads | Should -Be 0
        Test-AgUntouched
    }

    It 'si el código que lee Google no es el de pubspec.yaml, falla antes de confirmar' {
        $script:play.UploadCode = 36
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Throw '*36*pubspec.yaml*37*'
        Test-AgUntouched
    }

    It 'si Google recibió otro contenido (SHA-256), falla antes de confirmar' {
        $script:play.UploadSha = 'ff' * 32
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Throw '*SHA-256*'
        Test-AgUntouched
    }

    It 'un fallo al <Name> descarta la edición y deja la app como estaba' -ForEach @(
        @{ Name = 'subir'; Pattern = '^PUT https://upload'; Code = 403; Text = 'Version code 37 has already been used.'; Message = '*código de versión*' }
        @{ Name = 'asignar la pista'; Pattern = '^PUT :edits/e2/tracks'; Code = 400; Text = 'Only releases with status draft may be created on draft app.'; Message = '*PLAY_RELEASE_STATUS=draft*' }
        @{ Name = 'confirmar'; Pattern = ':commit'; Code = 400; Text = 'Changes cannot be sent for review automatically. Please set the query parameter changesNotSentForReview to true.'; Message = '*Play Console*' }
    ) {
        $script:play.Faults[$Pattern] = New-AgErrorReply $Code $Text
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Throw $Message
        $script:play.Calls[-1] | Should -Be 'DELETE :edits/e2'
        Test-AgUntouched
    }

    It 'si tampoco se puede descartar la edición, avisa y conserva el error original' {
        $script:play.Faults['^PUT https://upload'] = New-AgErrorReply 403 'Version code 37 has already been used.'
        $script:play.Faults['^DELETE :edits/e2'] = New-AgErrorReply 500 'Backend Error'
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Throw '*código de versión*'
        Get-AgText | Should -BeLike '*No se pudo descartar la edición*'
    }

    It 'reutiliza un paquete que Google Play ya tenía y lo publica' {
        $dir = New-AgProject
        $script:play.Bundles += @{ versionCode = 37; sha256 = $script:sha }
        Invoke-Ag $dir 'Apply'
        $script:play.Commits | Should -Be 1
        Get-AgText | Should -BeLike '*se reutiliza*Enviado y verificado*'
    }

    It 'si las pistas cambian entre el plan y la transacción, no sube' {
        $script:play.OnInsert = { param($p) if ($p.Opened -eq 2) { $p.Live['beta'] = @(New-AgRelease 37) } }
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Throw "*cambió*'beta'*"
        $script:play.Uploads | Should -Be 0
        Test-AgUntouched
    }

    It 'si el commit queda sin respuesta (<Code>) pero la pista lo muestra, termina con éxito' -ForEach @(@{ Code = 0 }, @{ Code = 503 }) {
        $script:play.Faults[':commit'] = New-AgReply $Code 'timeout'
        $script:play.OnInsert = { param($p) if ($p.Opened -eq 3) { $p.Live['production'] = @(New-AgRelease 37) } }
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Not -Throw
        Get-AgText | Should -BeLike '*Enviado y verificado*'
    }

    It 'si el commit queda sin respuesta y la pista no lo muestra, dice que no se sabe' {
        $script:play.Faults[':commit'] = New-AgReply 0 'timeout'
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Throw '*no se sabe*-Plan*'
        $script:play.Edits.Keys | Should -Not -Contain 'e3'
    }

    It 'si tras confirmar la pista no muestra la versión, falla y dice que Google ya aceptó el cambio' {
        $script:play.IgnoreCommit = $true
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Throw '*aceptó*production*37*Play Console*'
        $script:play.Edits.Count | Should -Be 0
    }

    It 'si tras confirmar no se puede leer la pista, no lo presenta como una publicación fallida' {
        $script:play.OnInsert = { param($p) if ($p.Commits) { $p.Faults['^GET '] = New-AgErrorReply 500 'Backend Error' } }
        { Invoke-Ag (New-AgProject) 'Apply' } | Should -Throw '*aceptó*Backend Error*'
        $script:play.Commits | Should -Be 1
    }
}
