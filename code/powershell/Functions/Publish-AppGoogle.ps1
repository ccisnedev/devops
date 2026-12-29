function Publish-AppGoogle {
    <#
    .SYNOPSIS
        Publica un Android App Bundle ya compilado en una pista de Google Play.

    .DESCRIPTION
        Se ejecuta desde la carpeta del proyecto Flutter, donde está pubspec.yaml, y hace lo
        mismo a mano y en CI: lo único que cambia entre ambientes es el env file.

            Publish-AppGoogle -Plan  -EnvFile .env.production -Bundle dist/app-release.aab
            Publish-AppGoogle -Apply -EnvFile .env.production -Bundle dist/app-release.aab [-AutoApprove]

        No compila ni firma: recibe el .aab. El env file da la cuenta que se suplanta
        (DEPLOY_SERVICE_ACCOUNT), el paquete (PLAY_PACKAGE_NAME), la pista (PLAY_TRACK) y,
        opcionales, el estado de la versión (PLAY_RELEASE_STATUS: completed o draft) y la
        carpeta de notas (PLAY_RELEASE_NOTES_DIR, un archivo <idioma>.txt por idioma).

        -Plan muestra la versión local, el paquete, lo que tiene cada pista y las notas. Para
        leer las pistas y los paquetes abre una edición y la descarta.

        No publica un código de versión menor que el que ya tiene la pista de destino: Google lo
        aceptaría y reemplazaría la versión actual por una anterior.

        -Apply es una transacción: abre una edición, sube el paquete, comprueba que Google lee
        el código de versión de pubspec.yaml, asigna la pista y confirma. Si algo falla antes de
        confirmar, descarta la edición y la app queda como estaba. Después lee la pista de nuevo.

        Termina cuando Google recibe los cambios. Con estado completed, Google los revisa y los
        publica al aprobarlos, salvo que la app tenga activada la publicación administrada en
        Play Console; entonces los libera una persona. La API no informa si está activada.

        Google admite una sola edición abierta por cuenta y app: no ejecute -Plan mientras otro
        -Apply con la misma cuenta esté en curso, porque lo invalida (ADR 0028).

    .PARAMETER Plan
        Muestra qué se publicaría y qué tiene hoy cada pista. No cambia nada en Google Play. Es
        el modo por omisión.

    .PARAMETER Apply
        Sube el paquete, asigna la pista, confirma y verifica. Repetirlo con la misma versión no
        sube nada.

    .PARAMETER EnvFile
        Env file del ambiente (por omisión .env). Producción es explícita.

    .PARAMETER Bundle
        Ruta del .aab compilado y firmado.

    .PARAMETER AutoApprove
        Aplica sin pedir confirmación. Para CI.

    .EXAMPLE
        Publish-AppGoogle -Plan -EnvFile .env.production -Bundle dist/app-release.aab

        Muestra el paquete, el contenido de las pistas y si -Apply publicaría.

    .EXAMPLE
        Publish-AppGoogle -Apply -EnvFile .env.production -Bundle dist/app-release.aab

        Muestra el plan, pide confirmación, publica y verifica.

    .EXAMPLE
        Publish-AppGoogle -Apply -EnvFile .env.production -Bundle dist/app-release.aab -AutoApprove

        Lo mismo sin confirmación, para un job de CI con identidad federada.

    .NOTES
        Requiere gcloud. La API de Google Play debe estar habilitada en el proyecto de la cuenta
        de servicio, y la cuenta debe estar invitada en Play Console.
        Version: 1.0.0
    #>
    [CmdletBinding(DefaultParameterSetName = 'Plan')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Plan')]
        [switch]$Plan,

        [Parameter(Mandatory, ParameterSetName = 'Apply')]
        [switch]$Apply,

        [Parameter(ParameterSetName = 'Plan')]
        [Parameter(ParameterSetName = 'Apply')]
        [string]$EnvFile = '.env',

        [Parameter(Mandatory, ParameterSetName = 'Plan')]
        [Parameter(Mandatory, ParameterSetName = 'Apply')]
        [string]$Bundle,

        [Parameter(ParameterSetName = 'Apply')]
        [switch]$AutoApprove
    )

    $ErrorActionPreference = 'Stop'
    Show-MacssBanner -Title 'Publish-AppGoogle'
    $mode = $PSCmdlet.ParameterSetName
    $here = (Get-Location).ProviderPath

    # ── Lo local, antes de pedir un token o llamar a Google ──────────────────────
    if (-not (Test-Path -LiteralPath $EnvFile -PathType Leaf)) {
        throw "No se encontró '$EnvFile'. El env file dice qué app y qué pista se publican."
    }
    $target  = Resolve-AppGoogleTarget -EnvVars (Read-DotEnv -Path $EnvFile).Env -EnvFile $EnvFile
    $version = Get-AppGoogleLocalVersion -Path $here
    $package = Get-AppGoogleBundle -Path $Bundle
    $notes   = @(Read-AppGoogleReleaseNotes -Path $target.NotesDir)
    if (-not (Find-MacssTool -Name 'gcloud')) {
        throw 'Falta en el PATH: gcloud. Publish-AppGoogle lo usa para obtener el token de la cuenta de despliegue.'
    }
    $label = "$($version.Name) ($($version.Code))"
    # Como se llaman las versiones creadas a mano en Play Console: "37 (1.4.2)".
    $releaseName = "$($version.Code) ($($version.Name))"

    # ── Lo publicado hoy ─────────────────────────────────────────────────────────
    $session = @{ Package = $target.PackageName; Token = (Get-AppGoogleAccessToken -ServiceAccount $target.ServiceAccount) }
    $state = Read-AppGoogleState -Session $session
    $tracks = $state.Tracks
    $intent = @{ Track = $target.Track; VersionCode = $version.Code; Status = $target.Status }
    $decision = Get-AppGoogleDecision -Tracks $tracks @intent

    Write-Host "  App:        $($target.PackageName)  (desde '$EnvFile')" -ForegroundColor Cyan
    Write-Host "  Pista:      '$($target.Track)', estado $($target.Status)" -ForegroundColor Cyan
    Write-Host '  Identidad:  DEPLOY_SERVICE_ACCOUNT (suplantada)' -ForegroundColor Cyan
    Write-Host "  Modo:       $($mode.ToUpper())" -ForegroundColor $(if ($mode -eq 'Plan') { 'Cyan' } else { 'Yellow' })
    Write-Host ''
    Write-Host "  Local:      $label" -ForegroundColor Cyan
    Write-Host "  Nombre:     $releaseName  (el de la versión en Play Console)" -ForegroundColor Cyan
    Write-Host "  Paquete:    $($package.Path)" -ForegroundColor Cyan
    Write-Host "              $([Math]::Round($package.Size / 1MB, 1)) MB, SHA-256 $($package.Sha256)" -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  Pistas:' -ForegroundColor Cyan
    foreach ($t in $tracks) {
        Write-Host "    $($t.Name): $(Format-AppGoogleReleases -Releases $t.Releases)" -ForegroundColor $(if ($t.Name -ceq $target.Track) { 'Cyan' } else { 'DarkGray' })
    }
    Write-Host ''
    Write-Host "  Notas:      $(if ($notes.Count -eq 0) { '(ninguna)' })" -ForegroundColor Cyan
    foreach ($n in $notes) {
        Write-Host "    $($n.Language) ($($n.Length)/$($script:AppGoogleNotesLimit))" -ForegroundColor Cyan
        foreach ($line in ($n.Text -split "`n")) { Write-Host "      $line" -ForegroundColor DarkGray }
    }
    Write-Host ''

    if ($decision.Action -eq 'nada') {
        Write-Host "  Sin cambios: $($decision.Reason)." -ForegroundColor Green
        $global:LASTEXITCODE = 0
        return
    }
    if ($decision.Action -eq 'detener') {
        if ($mode -eq 'Apply') { throw "No se publicó nada: $($decision.Reason)." }
        Write-Host "  -Apply se detendría: $($decision.Reason)." -ForegroundColor Yellow
        $global:LASTEXITCODE = 0
        return
    }

    Write-Host "  Hay cambios por publicar: $($decision.Reason)." -ForegroundColor Yellow
    Write-Host "  -Apply sube el paquete, lo asigna a '$($target.Track)', confirma la edición y lee la pista de nuevo." -ForegroundColor Yellow
    if ($target.Status -eq 'draft') {
        Write-Host '  Queda como borrador: se revisa y se lanza desde Play Console.' -ForegroundColor Yellow
    }
    else {
        Write-Host '  Google revisa los cambios y los publica al aprobarlos. Para decidir cuándo salen, active antes la publicación administrada en Play Console.' -ForegroundColor Yellow
    }
    $known = $state.Bundles | Where-Object { $_.Code -eq $version.Code } | Select-Object -First 1
    if ($state.BundlesError) {
        Write-Host "  No se pudo leer qué paquetes tiene Google Play: $($state.BundlesError)" -ForegroundColor Yellow
    }
    elseif ($known -and -not $known.Sha256) {
        Write-Host "  Google Play ya tiene un paquete con el código $($version.Code); se reutiliza si el archivo es idéntico." -ForegroundColor Yellow
    }
    elseif ($known -and $known.Sha256 -eq $package.Sha256) {
        Write-Host "  Google Play ya tiene este mismo paquete con el código $($version.Code) (SHA-256 idéntico); se reutiliza." -ForegroundColor Yellow
    }
    elseif ($known) {
        Write-Warning "Google Play ya tiene otro archivo con el código $($version.Code) (SHA-256 $($known.Sha256)). Es probable que rechace el local: suba el número de compilación en pubspec.yaml y compile de nuevo."
    }
    # Google no documenta si una actualización de la pista conserva las versiones que no se citan.
    $pending = @(($tracks | Where-Object { $_.Name -ceq $target.Track }).Releases | Where-Object { $_.Status -ne 'completed' })
    if ($pending.Count -gt 0) {
        Write-Warning "La pista '$($target.Track)' tiene una versión sin completar y esta publicación puede reemplazarla: $(Format-AppGoogleReleases -Releases $pending). Revísela en Play Console."
    }
    if ($mode -eq 'Plan') {
        $global:LASTEXITCODE = 0
        return
    }

    # Sin edición abierta mientras se espera la respuesta: cualquier cambio en Play Console la invalidaría.
    if (-not (Confirm-MacssChange -Action "Enviar $label a la pista '$($target.Track)' de $($target.PackageName), estado $($target.Status)" -AutoApprove:$AutoApprove)) {
        Write-Host '  Cancelado.' -ForegroundColor Yellow
        return
    }
    Write-Host ''

    # ── La transacción: nada es visible en Google Play hasta confirmar la edición ─
    $session.Token = Get-AppGoogleAccessToken -ServiceAccount $target.ServiceAccount
    $editId = New-AppGoogleEdit -Session $session
    $discard = $true
    try {
        $decision = Get-AppGoogleDecision -Tracks @(Get-AppGoogleTracks -Session $session -EditId $editId) @intent
        if ($decision.Action -ne 'publicar') { throw "No se publicó nada: Google Play cambió desde el plan, $($decision.Reason)." }

        Write-Host '  ─── Subida ───' -ForegroundColor Magenta
        $uploaded = Send-AppGoogleBundle -Session $session -EditId $editId -Bundle $package
        if ([long]$uploaded.versionCode -ne $version.Code) {
            throw "Google leyó el código de versión $($uploaded.versionCode) en el paquete y pubspec.yaml declara $($version.Code). El .aab no corresponde a esta versión: compile de nuevo. No se publicó nada."
        }
        if ($uploaded.sha256 -and $uploaded.sha256 -ne $package.Sha256) {
            throw "Google recibió un archivo distinto del local (SHA-256 $($uploaded.sha256)). Repita -Apply. No se publicó nada."
        }
        Write-Host "  Paquete recibido: código de versión $($uploaded.versionCode)" -ForegroundColor DarkGray

        # La subida puede tardar: el token se renueva para el resto de la transacción.
        $session.Token = Get-AppGoogleAccessToken -ServiceAccount $target.ServiceAccount
        Set-AppGoogleTrackRelease -Session $session -EditId $editId -Name $releaseName -Notes $notes @intent
        $unknown = Submit-AppGoogleEdit -Session $session -EditId $editId
        $discard = $false
    }
    finally { if ($discard) { Remove-AppGoogleEdit -Session $session -EditId $editId } }
    Write-Host ''

    # ── Verificar ────────────────────────────────────────────────────────────────
    Write-Host '  ─── Verificación ───' -ForegroundColor Magenta
    $why = Test-AppGoogleRelease -Session $session @intent
    if ($why -and $unknown) {
        throw "La confirmación quedó sin respuesta y no se sabe si Google aplicó el cambio: $why. Ejecute -Plan antes de repetir.`n$unknown"
    }
    if ($why) {
        throw "Google aceptó los cambios, pero no se pudieron verificar: $why. Revise la versión en Play Console antes de repetir."
    }
    Write-Host "  Enviado y verificado: $label en la pista '$($target.Track)' de $($target.PackageName), estado $($target.Status)" -ForegroundColor Green
    Write-Host ''
}
