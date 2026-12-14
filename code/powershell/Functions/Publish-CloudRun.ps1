function Publish-CloudRun {
    <#
    .SYNOPSIS
        Despliega un servicio en Cloud Run desde su declaración versionada.

    .DESCRIPTION
        Se ejecuta desde la carpeta de la API (code/api), donde vive cloudrun.yaml, y hace
        lo mismo a mano y en CI: lo único que cambia entre ambientes es el env file.

            Publish-CloudRun -Plan     -EnvFile .env.production
            Publish-CloudRun -Apply    -EnvFile .env.production [-AutoApprove] [-Traffic 30]
            Publish-CloudRun -Rollback -EnvFile .env.production [-AutoApprove]

        El servicio completo se declara en una plantilla (clave `template`). Los valores
        ${NOMBRE} salen del env file; IMAGE, REVISION y APP_VERSION los pone el cmdlet.

        -Apply construye la imagen y la cita por digest, crea la revisión sin tráfico con
        la etiqueta `candidata`, la verifica por su URL propia y solo entonces le mueve
        el tráfico. Si no verifica, la revisión queda sin tráfico y el cmdlet falla.

        Toda llamada a Google Cloud suplanta la cuenta DEPLOY_SERVICE_ACCOUNT del env file.

    .PARAMETER Init
        Genera en el directorio actual los archivos del proyecto (cloudrun.yaml,
        deploy/service.yaml y .env.example) a partir de las plantillas. No sobrescribe
        los que existan y no hace ninguna acción remota (ADR 0002).

    .PARAMETER Plan
        Muestra qué revisión se crearía y qué cambia respecto del servicio vivo. No modifica nada.

    .PARAMETER Apply
        Construye, despliega, verifica y promueve. Repetirlo sin cambios no crea otra revisión.

    .PARAMETER Rollback
        Devuelve el 100 % del tráfico a la revisión que lo tenía antes del último despliegue.

    .PARAMETER Traffic
        Porcentaje de tráfico para la revisión nueva (por omisión 100). El resto queda en
        las revisiones que lo tenían. Para completar la adopción se repite -Apply.

    .PARAMETER EnvFile
        Env file del ambiente (por omisión .env). Producción es explícita.

    .PARAMETER AutoApprove
        Aplica sin pedir confirmación. Para CI.

    .PARAMETER AllowDirty
        Permite desplegar con cambios sin commit. El nombre de la revisión los delata.

    .NOTES
        Requiere Docker y gcloud.
        Version: 1.0.0
    #>
    [CmdletBinding(DefaultParameterSetName = 'Plan')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Init')]
        [switch]$Init,

        [Parameter(Mandatory, ParameterSetName = 'Plan')]
        [switch]$Plan,

        [Parameter(Mandatory, ParameterSetName = 'Apply')]
        [switch]$Apply,

        [Parameter(Mandatory, ParameterSetName = 'Rollback')]
        [switch]$Rollback,

        [Parameter(ParameterSetName = 'Apply')]
        [ValidateRange(1, 100)]
        [int]$Traffic = 100,

        [Parameter(ParameterSetName = 'Plan')]
        [Parameter(ParameterSetName = 'Apply')]
        [Parameter(ParameterSetName = 'Rollback')]
        [string]$EnvFile = '.env',

        [Parameter(ParameterSetName = 'Apply')]
        [Parameter(ParameterSetName = 'Rollback')]
        [switch]$AutoApprove,

        [Parameter(ParameterSetName = 'Plan')]
        [Parameter(ParameterSetName = 'Apply')]
        [switch]$AllowDirty
    )

    $ErrorActionPreference = 'Stop'
    Show-MacssBanner -Title 'Publish-CloudRun'

    if ($Init) {
        Copy-MacssScaffold -Cmdlet 'Publish-CloudRun' -Files 'cloudrun.yaml', 'deploy/service.yaml', '.env.example'
        Write-Host ''
        Write-Host '  Siguiente paso: complete cloudrun.yaml y deploy/service.yaml, copie .env.example a .env y ejecute -Plan.' -ForegroundColor Cyan
        return
    }

    $config = Read-CloudRunConfig
    if (-not (Test-Path -LiteralPath $EnvFile)) {
        throw "No se encontró '$EnvFile'. El env file dice a qué proyecto se despliega; vea .env.example."
    }
    $envVars = (Read-DotEnv -Path $EnvFile).Env
    $target  = Resolve-CloudRunTarget -EnvVars $envVars -EnvFile $EnvFile
    $mode    = $PSCmdlet.ParameterSetName
    $service = $config.service

    Write-Host "  Destino:  $($target.Project) / $($target.Region)  (desde '$EnvFile')" -ForegroundColor Cyan
    Write-Host "  Servicio: $service" -ForegroundColor Cyan
    Write-Host "  Cuenta:   $($target.ServiceAccount)" -ForegroundColor Cyan
    Write-Host "  Modo:     $($mode.ToUpper())" -ForegroundColor $(if ($mode -eq 'Plan') { 'Cyan' } else { 'Yellow' })
    Write-Host ''

    $live    = Get-CloudRunService -Target $target -Service $service
    $liveTraffic = Get-CloudRunTraffic -Service $live

    function Show-Traffic([hashtable[]]$Entries, [string]$Title) {
        Write-Host "  ─── $Title ───" -ForegroundColor Magenta
        if (@($Entries).Count -eq 0) { Write-Host '  (el servicio todavía no existe)' -ForegroundColor DarkGray }
        foreach ($t in $Entries) {
            $tag = if ($t.Tag) { "  [$($t.Tag)]" } else { '' }
            Write-Host ("  {0,4} %  {1}{2}" -f $t.Percent, $t.Revision, $tag)
        }
        Write-Host ''
    }
    function Get-Share([hashtable[]]$Entries, [string]$Revision) {
        [int](@($Entries | Where-Object { $_.Revision -eq $Revision } | ForEach-Object { $_.Percent } | Measure-Object -Sum).Sum)
    }
    function Invoke-TrafficUpdate([string[]]$Arguments, [string]$What) {
        $r = Invoke-CloudRunGcloud -Target $target -Arguments (@('run', 'services', 'update-traffic', $service, "--region=$($target.Region)") + $Arguments)
        if ($r.ExitCode -ne 0) { throw "No se pudo $What`:`n$($r.Error)" }
    }

    # ── Rollback ─────────────────────────────────────────────────────────────────
    if ($mode -eq 'Rollback') {
        if (-not $live) { throw "El servicio '$service' no existe en $($target.Project)." }
        Show-Traffic $liveTraffic 'Tráfico actual'
        $previous = @($liveTraffic | Where-Object { $_.Tag -eq $script:CloudRunPreviousTag }) | Select-Object -First 1
        if (-not $previous) {
            throw "No hay revisión marcada como '$($script:CloudRunPreviousTag)': el servicio no tiene un despliegue previo al que volver."
        }
        if ((Get-Share $liveTraffic $previous.Revision) -eq 100) {
            Write-Host "  '$($previous.Revision)' ya tiene el 100 % del tráfico." -ForegroundColor Green
            return
        }
        if (-not (Confirm-MacssChange -Action "Devolver el 100 % del tráfico de '$service' a '$($previous.Revision)'" -AutoApprove:$AutoApprove)) {
            Write-Host '  Cancelado.' -ForegroundColor Yellow
            return
        }
        Invoke-TrafficUpdate @("--to-revisions=$($previous.Revision)=100") 'devolver el tráfico'
        Show-Traffic (Get-CloudRunTraffic -Service (Get-CloudRunService -Target $target -Service $service)) 'Tráfico después del rollback'
        Write-Host "  Rollback hecho: '$($previous.Revision)' atiende el 100 %." -ForegroundColor Green
        return
    }

    # ── Qué se desplegaría ───────────────────────────────────────────────────────
    $clean = Test-CleanWorktree -Path (Get-Location).Path
    if (-not $clean -and -not $AllowDirty -and $mode -eq 'Apply') {
        throw 'Hay cambios sin commit en esta carpeta. Lo que se despliega debe ser un commit; use -AllowDirty solo para pruebas.'
    }
    $version = Get-CloudRunVersion -Path $config.version_file -Pattern $config.version_pattern
    $sha = (& git rev-parse --short=7 HEAD 2>$null | Out-String).Trim()
    if (-not $sha) { throw 'Publish-CloudRun necesita un repositorio git con al menos un commit.' }
    # Sin commit, el commit no dice qué código va: la huella de lo no confirmado entra en
    # el nombre de la revisión, para que un cambio nuevo no se tome por ya desplegado.
    $dirty = ''
    if (-not $clean) {
        $sha   = "$sha-dirty"
        $dirty = Get-CloudRunDirtyFingerprint -Path (Get-Location).Path
    }

    $values = @{}
    foreach ($k in $envVars.Keys) { $values[$k] = $envVars[$k] }
    $values['APP_VERSION'] = $version
    $template = Get-Content -LiteralPath $config.template -Raw
    if ($template -match '(?m)^\s*traffic\s*:') {
        throw "La plantilla '$($config.template)' declara 'traffic'. El tráfico lo administra Publish-CloudRun: quite ese bloque."
    }

    # Huella de la configuración: el YAML generado sin imagen ni nombre de revisión.
    $configYaml = Expand-CloudRunTemplate -Template $template -Values ($values + @{ IMAGE = '__IMAGE__'; REVISION = '__REVISION__' })
    $revision   = Get-CloudRunRevisionName -Service $service -Version $version -ShortSha $sha -ConfigYaml $configYaml -DirtyFingerprint $dirty
    $imageTag   = "$($target.Repository)/${service}:$version-$sha"

    $exists = (Invoke-CloudRunGcloud -Target $target -Arguments @(
            'run', 'revisions', 'describe', $revision, "--region=$($target.Region)", '--format=value(metadata.name)')).ExitCode -eq 0
    $share = Get-Share $liveTraffic $revision

    Show-Traffic $liveTraffic 'Tráfico actual'
    Write-Host "  Versión:   $version" -ForegroundColor Cyan
    Write-Host "  Revisión:  $revision  $(if ($exists) { '(ya existe)' } else { '(nueva)' })" -ForegroundColor Cyan
    Write-Host "  Imagen:    $imageTag" -ForegroundColor Cyan
    Write-Host ''

    # Diferencia de variables respecto de la revisión que hoy atiende más tráfico.
    $desiredEnv = @{}
    foreach ($e in @((ConvertFrom-Yaml $configYaml).spec.template.spec.containers[0].env)) { if ($e) { $desiredEnv[$e.name] = "$($e.value)" } }
    $liveEnv = @{}
    if ($live) { foreach ($e in @($live.spec.template.spec.containers[0].env)) { if ($e) { $liveEnv[$e.name] = "$($e.value)" } } }
    $changes = @()
    foreach ($n in ($desiredEnv.Keys | Sort-Object)) {
        if (-not $liveEnv.ContainsKey($n)) { $changes += "+ $n = $($desiredEnv[$n])" }
        elseif ($liveEnv[$n] -ne $desiredEnv[$n]) { $changes += "~ $n : $($liveEnv[$n]) -> $($desiredEnv[$n])" }
    }
    foreach ($n in ($liveEnv.Keys | Sort-Object)) { if (-not $desiredEnv.ContainsKey($n)) { $changes += "- $n" } }
    if ($live -and $changes.Count -gt 0) {
        Write-Host '  ─── Variables que cambian ───' -ForegroundColor Magenta
        $changes | ForEach-Object { Write-Host "  $_" }
        Write-Host ''
    }

    $todo = if ($exists -and $share -ge $Traffic) { 'nada' } elseif ($exists) { 'promover' } else { 'desplegar' }
    switch ($todo) {
        'nada'      { Write-Host "  Sin cambios: '$revision' ya existe y atiende el $share % del tráfico." -ForegroundColor Green; return }
        'promover'  { Write-Host "  '$revision' ya existe con el $share % del tráfico: -Apply la verifica y la lleva al $Traffic %." -ForegroundColor Yellow }
        'desplegar' { Write-Host "  -Apply construye la imagen, crea '$revision' sin tráfico, la verifica y la lleva al $Traffic %." -ForegroundColor Yellow }
    }
    if ($mode -eq 'Plan') {
        # Las consultas del plan (por ejemplo, una revisión que aún no existe) dejan códigos
        # de salida distintos de cero que no son fallos: un plan generado termina en 0.
        $global:LASTEXITCODE = 0
        return
    }

    if (-not (Confirm-MacssChange -Action "Desplegar '$revision' en $($target.Project) con el $Traffic % del tráfico" -AutoApprove:$AutoApprove)) {
        Write-Host '  Cancelado.' -ForegroundColor Yellow
        return
    }
    Write-Host ''

    # ── Construir y crear la revisión candidata ──────────────────────────────────
    if ($todo -eq 'desplegar') {
        Write-Host '  ─── Imagen ───' -ForegroundColor Magenta
        & docker build -f $config.dockerfile -t $imageTag $config.context 2>&1 | ForEach-Object { Write-Verbose "$_" }
        if ($LASTEXITCODE -ne 0) { throw "docker build falló (código $LASTEXITCODE). Repita con -Verbose para ver la salida." }

        # Credenciales del registro en una configuración de Docker propia y temporal:
        # no se toca la sesión de Docker de quien despliega.
        $dockerConfig = Join-Path ([IO.Path]::GetTempPath()) ("macss-docker-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $dockerConfig | Out-Null
        try {
            $registry = ($target.Repository -split '/')[0]
            $token = & gcloud auth print-access-token "--impersonate-service-account=$($target.ServiceAccount)" 2>$null
            if ($LASTEXITCODE -ne 0 -or -not $token) { throw "No se pudo obtener un token de '$($target.ServiceAccount)' para subir la imagen." }
            ($token | Out-String).Trim() | & docker --config $dockerConfig login -u oauth2accesstoken --password-stdin "https://$registry" 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "No se pudo iniciar sesión en el registro '$registry'." }
            $push = & docker --config $dockerConfig push $imageTag 2>&1 | ForEach-Object { "$_" }
            if ($LASTEXITCODE -ne 0) { throw "docker push falló:`n$(($push | Select-Object -Last 5) -join "`n")" }
        }
        finally { Remove-Item -LiteralPath $dockerConfig -Recurse -Force -ErrorAction SilentlyContinue }

        $digestLine = @($push | Where-Object { $_ -match 'digest:\s*(sha256:[0-9a-f]{64})' }) | Select-Object -Last 1
        if (-not $digestLine -or $digestLine -notmatch '(sha256:[0-9a-f]{64})') { throw 'No se pudo leer el digest de la imagen subida.' }
        $image = "$($target.Repository)/$service@$($Matches[1])"
        Write-Host "  $image" -ForegroundColor DarkGray
        Write-Host ''

        Write-Host '  ─── Revisión candidata (sin tráfico) ───' -ForegroundColor Magenta
        $yaml = Expand-CloudRunTemplate -Template $template -Values ($values + @{ IMAGE = $image; REVISION = $revision })
        $yaml = $yaml.TrimEnd() + "`n" + (ConvertTo-CloudRunTrafficYaml -Live $liveTraffic -Candidate $revision) + "`n"
        $yamlFile = Join-Path ([IO.Path]::GetTempPath()) "$revision.yaml"
        [IO.File]::WriteAllText($yamlFile, ($yaml -replace "`r`n", "`n"))
        try {
            $r = Invoke-CloudRunGcloud -Target $target -Arguments @('run', 'services', 'replace', $yamlFile, "--region=$($target.Region)")
            if ($r.ExitCode -ne 0) { throw "No se pudo crear la revisión '$revision':`n$($r.Error)" }
        }
        finally { Remove-Item -LiteralPath $yamlFile -Force -ErrorAction SilentlyContinue }
        Write-Host "  $revision creada." -ForegroundColor DarkGray
        Write-Host ''
    }

    # ── Verificar por la URL de la candidata ─────────────────────────────────────
    $live    = Get-CloudRunService -Target $target -Service $service
    $liveTraffic = Get-CloudRunTraffic -Service $live
    $candidate = @($liveTraffic | Where-Object { $_.Tag -eq $script:CloudRunCandidateTag -and $_.Revision -eq $revision }) | Select-Object -First 1
    if (-not $candidate) {
        Invoke-TrafficUpdate @("--update-tags=$($script:CloudRunCandidateTag)=$revision") 'etiquetar la revisión candidata'
        $live    = Get-CloudRunService -Target $target -Service $service
        $liveTraffic = Get-CloudRunTraffic -Service $live
        $candidate = @($liveTraffic | Where-Object { $_.Tag -eq $script:CloudRunCandidateTag -and $_.Revision -eq $revision }) | Select-Object -First 1
    }
    if (-not $candidate -or -not $candidate.Url) { throw "No se encontró la URL de la revisión candidata '$revision'." }

    Write-Host '  ─── Verificación de la candidata ───' -ForegroundColor Magenta
    Write-Host "  $($candidate.Url)" -ForegroundColor DarkGray
    $failures = @(Test-CloudRunRevision -Target $target -BaseUrl $candidate.Url -Audience $live.status.url -Version $version -Revision $revision -Checks $config.verify)
    Write-Host ''
    if ($failures.Count -gt 0) {
        $kept = Get-Share $liveTraffic $revision
        throw "La revisión '$revision' no verificó ($($failures -join '; ')). Queda con el $kept % del tráfico; el servicio sigue como estaba."
    }

    # ── Promover ─────────────────────────────────────────────────────────────────
    $share = Get-Share $liveTraffic $revision
    if ($share -lt $Traffic) {
        $promote = @("--to-revisions=$revision=$Traffic")
        # Si una sola revisión tenía todo el tráfico, es a la que vuelve -Rollback.
        $sole = @($liveTraffic | Where-Object { $_.Percent -eq 100 -and $_.Revision -ne $revision }) | Select-Object -First 1
        if ($sole) { $promote += "--update-tags=$($script:CloudRunPreviousTag)=$($sole.Revision)" }
        Invoke-TrafficUpdate $promote 'mover el tráfico a la revisión nueva'
    }
    Show-Traffic (Get-CloudRunTraffic -Service (Get-CloudRunService -Target $target -Service $service)) 'Tráfico después del despliegue'
    Write-Host "  Desplegado y verificado: $revision" -ForegroundColor Green
    Write-Host "  $($live.status.url)" -ForegroundColor DarkGray
    Write-Host ''
}
