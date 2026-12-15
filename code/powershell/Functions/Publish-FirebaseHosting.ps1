function Publish-FirebaseHosting {
    <#
    .SYNOPSIS
        Compila una web Flutter y la publica en un sitio de Firebase Hosting.

    .DESCRIPTION
        Se ejecuta desde la carpeta del proyecto Flutter, donde están pubspec.yaml,
        firebase.json y .firebaserc, y hace lo mismo a mano y en CI: lo único que cambia
        entre ambientes es el env file.

            Publish-FirebaseHosting -Plan  -EnvFile .env.production
            Publish-FirebaseHosting -Apply -EnvFile .env.production [-AutoApprove]

        El env file da el proyecto (GCP_PROJECT), el target de Hosting de firebase.json
        (FIREBASE_HOSTING_TARGET) y, opcionalmente, la cuenta que se suplanta
        (DEPLOY_SERVICE_ACCOUNT). El resto de sus claves son los dart-defines del build
        (ADR 0018). Cabeceras, rewrites y el mapeo de targets siguen en firebase.json y
        .firebaserc, que el cmdlet no modifica.

        -Plan lee lo publicado en el canal live sin compilar: -Apply deja en el mensaje de
        la release la versión de pubspec.yaml, el commit y una huella de los dart-defines.
        Si coinciden con los locales, no hay nada que publicar.

        -Apply compila en modo release, publica solo el target con `firebase deploy --only
        hosting:<target>` y verifica que el sitio responde 200 y declara la versión nueva.
        Si no verifica, falla y dice cómo volver a la versión anterior.

        La CLI de Firebase se autentica con Application Default Credentials, nunca con
        `firebase login` ni FIREBASE_TOKEN (ADR 0021).

    .PARAMETER Plan
        Muestra proyecto, sitio, versión local, versión publicada y si hay cambios. No compila
        ni modifica nada. Es el modo por omisión.

    .PARAMETER Apply
        Compila, publica y verifica. Repetirlo sin cambios no compila ni publica.

    .PARAMETER EnvFile
        Env file del ambiente (por omisión .env). Producción es explícita.

    .PARAMETER AutoApprove
        Aplica sin pedir confirmación. Para CI.

    .PARAMETER AllowDirty
        Permite publicar con cambios sin commit. La marca de la release lo delata
        (`<commit>-dirty-<huella>`).

    .EXAMPLE
        Publish-FirebaseHosting -Plan -EnvFile .env.production

        Muestra qué versión está publicada en el sitio del env file y si -Apply publicaría.

    .EXAMPLE
        Publish-FirebaseHosting -Apply -EnvFile .env.production

        Compila, pide confirmación, publica y verifica.

    .EXAMPLE
        Publish-FirebaseHosting -Apply -EnvFile .env.production -AutoApprove

        Lo mismo sin confirmación, para un job de CI con identidad federada.

    .NOTES
        Requiere flutter, firebase (firebase-tools), gcloud y git.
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

        [Parameter(ParameterSetName = 'Apply')]
        [switch]$AutoApprove,

        [Parameter(ParameterSetName = 'Plan')]
        [Parameter(ParameterSetName = 'Apply')]
        [switch]$AllowDirty
    )

    $ErrorActionPreference = 'Stop'
    Show-MacssBanner -Title 'Publish-FirebaseHosting'
    $mode = $PSCmdlet.ParameterSetName
    $here = (Get-Location).ProviderPath

    # ── Lo que se necesita, antes de consultar ni compilar nada ──────────────────
    if (-not (Test-Path -LiteralPath $EnvFile -PathType Leaf)) {
        throw "No se encontró '$EnvFile'. El env file dice a qué proyecto y sitio se publica."
    }
    $envVars = (Read-DotEnv -Path $EnvFile).Env
    $target  = Resolve-FirebaseHostingTarget -EnvVars $envVars -EnvFile $EnvFile
    $hosting = Read-FirebaseHostingConfig -Target $target.Target -Project $target.Project -Path $here
    Assert-FirebaseHostingTools

    $clean = Test-CleanWorktree -Path $here
    if (-not $clean -and -not $AllowDirty -and $mode -eq 'Apply') {
        throw 'Hay cambios sin commit en esta carpeta. Lo que se publica debe ser un commit; use -AllowDirty solo para pruebas.'
    }

    # Dart-defines (ADR 0018): el contrato del .env.example se comprueba con el env file
    # completo; al build llegan sin las claves de despliegue.
    $buildEnv = Get-FlutterBuildEnv -Path $EnvFile
    $problems = @(Test-FlutterEnvContract -ProjectRoot $here -BuildEnv $buildEnv)
    if ($problems.Count) {
        throw ("El env file no cumple el .env.example del proyecto:`n  - " + ($problems -join "`n  - "))
    }
    $defines = Get-FirebaseHostingDefines -Defines $buildEnv.Defines

    $local = @{
        Version = Get-CloudRunVersion -Path (Join-Path $here 'pubspec.yaml')
        Commit  = Get-FirebaseLocalCommit -Path $here -Clean $clean
        Config  = Get-FirebaseHostingConfigHash -Defines $defines
    }
    $marker = New-FirebaseHostingMarker @local

    # ── Lo publicado hoy ─────────────────────────────────────────────────────────
    $token = Get-FirebaseAccessToken -ServiceAccount $target.ServiceAccount
    $readLive = {
        $channel = Get-FirebaseHostingChannel -Project $target.Project -Site $hosting.Site -Token $token -ServiceAccount $target.ServiceAccount
        ConvertFrom-FirebaseHostingChannel -Site $hosting.Site -Channel $channel -ReadSiteVersion { param($u) Get-FirebaseSiteVersion -Url $u }
    }
    $live = & $readLive
    $decision = Get-FirebaseHostingDecision -Local $local -Live $live

    $identity = if ($target.ServiceAccount) { 'DEPLOY_SERVICE_ACCOUNT (suplantada)' } else { 'la sesión actual (sin DEPLOY_SERVICE_ACCOUNT)' }
    $liveText = if (-not $live.Version) { 'sin versión conocida' }
                elseif ($live.Commit) { "$($live.Version)  (commit $($live.Commit))" }
                else { "$($live.Version)  (commit desconocido, de version.json)" }
    $defineNames = if ($defines.Count) { ($defines.Keys | Sort-Object) -join ', ' } else { '(ninguno)' }

    Write-Host "  Proyecto:   $($target.Project)  (desde '$EnvFile')" -ForegroundColor Cyan
    Write-Host "  Sitio:      $($hosting.Site)  (target '$($target.Target)')" -ForegroundColor Cyan
    Write-Host "  URL:        $($live.Url)" -ForegroundColor Cyan
    Write-Host "  Identidad:  $identity" -ForegroundColor Cyan
    Write-Host "  Modo:       $($mode.ToUpper())" -ForegroundColor $(if ($mode -eq 'Plan') { 'Cyan' } else { 'Yellow' })
    Write-Host ''
    Write-Host "  Local:      $($local.Version)  (commit $($local.Commit))" -ForegroundColor Cyan
    Write-Host "  Publicada:  $liveText" -ForegroundColor Cyan
    Write-Host "  Defines:    $defineNames" -ForegroundColor Cyan
    Write-Host ''
    foreach ($key in @($buildEnv.SecretLikeKeys | Where-Object { $defines.Contains($_) })) {
        Write-Warning "La clave '$key' parece un secreto y quedará en el JavaScript publicado."
    }

    if ($decision.Action -eq 'nada') {
        Write-Host "  Sin cambios: $($decision.Reason)." -ForegroundColor Green
        $global:LASTEXITCODE = 0
        return
    }
    Write-Host "  Hay cambios por publicar: $($decision.Reason)." -ForegroundColor Yellow
    Write-Host "  -Apply compila en modo release, publica solo '$($hosting.Only)' y verifica el sitio." -ForegroundColor Yellow
    if ($mode -eq 'Plan') {
        $global:LASTEXITCODE = 0
        return
    }

    # Las credenciales de la CLI se comprueban antes de compilar: un build no debe terminar
    # en una publicación imposible.
    $adcSource = Resolve-FirebaseAdcSource

    if (-not (Confirm-MacssChange -Action "Publicar $($local.Version) en el sitio '$($hosting.Site)' de $($target.Project)" -AutoApprove:$AutoApprove)) {
        Write-Host '  Cancelado.' -ForegroundColor Yellow
        return
    }
    Write-Host ''

    # ── Compilar ─────────────────────────────────────────────────────────────────
    Write-Host '  ─── Compilación (flutter build web --release) ───' -ForegroundColor Magenta
    $defineFile = if ($defines.Count) { New-FlutterDefineFile -Defines $defines } else { $null }
    try {
        $build = Invoke-FlutterProcess -Arguments (Get-FlutterWebBuildArguments -DefineFile $defineFile)
    }
    finally {
        if ($defineFile) { Remove-Item -LiteralPath $defineFile -Force -ErrorAction SilentlyContinue }
    }
    if ($build.ExitCode -ne 0) {
        $tail = ($build.Output | Select-Object -Last 15) -join "`n"
        throw "flutter build web falló (código $($build.ExitCode)). No se publicó nada.`n$tail"
    }
    $output = Join-Path $here $script:FirebaseFlutterWebOutput
    foreach ($f in 'index.html', 'version.json') {
        if (-not (Test-Path -LiteralPath (Join-Path $output $f) -PathType Leaf)) {
            throw "El build no dejó '$($script:FirebaseFlutterWebOutput)/$f'. No se publicó nada."
        }
    }
    Write-Host "  $($script:FirebaseFlutterWebOutput) listo." -ForegroundColor DarkGray
    Write-Host ''

    # ── Publicar solo el target ──────────────────────────────────────────────────
    Write-Host "  ─── Publicación (firebase deploy --only $($hosting.Only)) ───" -ForegroundColor Magenta
    $work = New-FirebaseWorkDirectory
    try {
        $credentials = New-FirebaseCliCredentials -SourcePath $adcSource -Directory $work -ServiceAccount $target.ServiceAccount
        $deployArgs = Get-FirebaseDeployArguments -Only $hosting.Only -Project $target.Project -Message $marker
        $deploy = Invoke-FirebaseCli -Arguments $deployArgs -Credentials $credentials -ConfigHome (Join-Path $work 'config')
    }
    finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    $rollback = Get-FirebaseHostingRollbackHint -Project $target.Project -Site $hosting.Site -VersionId $live.VersionId
    if ($deploy.ExitCode -ne 0) {
        throw "firebase deploy falló (código $($deploy.ExitCode)). Revise la salida anterior. Si llegó a publicar: $rollback"
    }
    Write-Host ''

    # ── Verificar ────────────────────────────────────────────────────────────────
    Write-Host '  ─── Verificación ───' -ForegroundColor Magenta
    Write-Host "  $($live.Url)" -ForegroundColor DarkGray
    # El build puede tardar: $readLive usa un token nuevo para leer la release publicada.
    $token = Get-FirebaseAccessToken -ServiceAccount $target.ServiceAccount
    $failures = @(Test-FirebaseHostingSite -Url $live.Url -Expected $local -ReadLive $readLive)
    Write-Host ''
    if ($failures.Count -gt 0) {
        throw "El sitio '$($hosting.Site)' no verificó ($($failures -join '; ')). $rollback"
    }
    Write-Host "  Publicado y verificado: $($local.Version) (commit $($local.Commit)) en $($hosting.Site)" -ForegroundColor Green
    Write-Host "  $($live.Url)" -ForegroundColor DarkGray
    Write-Host ''
}
