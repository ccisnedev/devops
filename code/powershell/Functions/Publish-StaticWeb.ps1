<#
.SYNOPSIS
Compila un sitio estático en local y lo publica en un servidor Linux con nginx, vía SSH.

.DESCRIPTION
`Publish-StaticWeb` publica cualquier sitio que se compile a archivos (un export de Next.js,
Vite, Astro, Flutter Web...). No sabe compilar cada framework: ejecuta el `build.command` de
publish.yaml y publica la carpeta `build.output` (ADR 0023).

- name y version salen de package.json o, si no hay, de pubspec.yaml; publish.yaml puede fijar
  `name`.
- Cada release se identifica por versión y commit (v1.2.3+abc1234). Un árbol con cambios sin
  commitear falla, salvo -AllowDirty (ADR 0003).
- El build recibe las variables del env file elegido con -EnvFile, sin las MACSS_*: la URL de la
  API de UAT y la de producción dan sitios distintos.
- Se instala en /var/www/<name>/releases/<release> y se mueve el symlink `current` de forma
  atómica.
- Si no existe /etc/nginx/sites-available/<name>, crea un site en el puerto de publish.yaml. Uno
  existente no se modifica.
- Al final comprueba que el puerto sirve el release recién publicado, leyendo el
  `macss-release.json` que el módulo escribe en el sitio.
- -ShowReleases lista los releases del servidor y marca `current` y `previous`; -RollbackTo
  vuelve a uno de ellos sin compilar ni subir nada (ADR 0026). Cada despliegue y cada rollback
  quedan en <app>/.macss/history.
- Con `releases.keep: N` en publish.yaml, después de un despliegue que verificó se borran los
  releases más viejos hasta que queden N (ADR 0033). -PruneReleases hace lo mismo sin desplegar.

Se ejecuta desde la carpeta del sitio, donde están:
  - publish.yaml               (puerto, build y rutas; se genera con -Init)
  - package.json o pubspec.yaml (name, version)
  - .env / .env.production     (MACSS_DEPLOY_SSH_ALIAS y las variables del build; gitignored)

.PARAMETER Init
Genera publish.yaml y siembra MACSS_DEPLOY_SSH_ALIAS en .env y .env.production.

.PARAMETER Plan
Muestra lo que hará -Apply sin hacer cambios, con el estado real del servidor.

.PARAMETER Apply
Compila, empaqueta, sube, instala y verifica.

.PARAMETER EnvFile
Env file que selecciona el entorno (default .env). Producción es explícita:
-EnvFile .env.production.

.PARAMETER ShowReleases
Lista los releases del servidor (fecha, tamaño, si están completos), marca `current` y
`previous`, y muestra cómo volver a uno. Solo lee.

.PARAMETER RollbackTo
Release al que volver: `previous` o el nombre exacto que da -ShowReleases. Sin -Apply solo muestra
el plan. Con -Apply valida el destino, mueve `current`, verifica lo servido y, si la verificación
falla, vuelve al release en que estaba.

.PARAMETER PruneReleases
Borra los releases viejos sin desplegar, con las reglas de releases.keep (ADR 0033): nunca
current, previous ni uno que use un proceso. Sin -Apply solo muestra qué borraría y cuánto
libera. No compila, no sube nada ni mira el árbol git.

.PARAMETER Keep
Con -PruneReleases: cuántos releases conservar (mínimo 2), en lugar del releases.keep de
publish.yaml.

.PARAMETER AllowDirty
Publica aunque el árbol tenga cambios sin commitear. La release se marca -dirty.

.PARAMETER Force
Publica aunque el plan detecte problemas bloqueantes (ADR 0009).

.EXAMPLE
Publish-StaticWeb -Init

.EXAMPLE
Publish-StaticWeb -Plan -EnvFile .env.uat

.EXAMPLE
Publish-StaticWeb -Apply -EnvFile .env.production

.EXAMPLE
Publish-StaticWeb -EnvFile .env.production -ShowReleases

.EXAMPLE
Publish-StaticWeb -EnvFile .env.production -RollbackTo previous -Plan

.EXAMPLE
Publish-StaticWeb -EnvFile .env.production -RollbackTo v1.2.3+abc1234 -Apply

.EXAMPLE
Publish-StaticWeb -EnvFile .env.production -PruneReleases

.EXAMPLE
Publish-StaticWeb -EnvFile .env.production -PruneReleases -Keep 3 -Apply
#>
function Publish-StaticWeb {

    [CmdletBinding(DefaultParameterSetName = 'Apply')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Init',
            HelpMessage = "Generate the configuration file (publish.yaml)")]
        [switch]$Init,

        [Parameter(Mandatory, ParameterSetName = 'Plan',
            HelpMessage = "Dry-run: show what -Apply would do, without making changes")]
        [Parameter(ParameterSetName = 'RollbackPlan',
            HelpMessage = "Show the rollback plan without making changes (the default for -RollbackTo)")]
        [Parameter(ParameterSetName = 'PrunePlan',
            HelpMessage = "Show which releases would be deleted, without deleting (the default for -PruneReleases)")]
        [switch]$Plan,

        [Parameter(Mandatory, ParameterSetName = 'Apply',
            HelpMessage = "Build, upload, install and verify the site")]
        [Parameter(Mandatory, ParameterSetName = 'RollbackApply',
            HelpMessage = "Move 'current' to the release, verify it and revert if it fails")]
        [Parameter(Mandatory, ParameterSetName = 'PruneApply',
            HelpMessage = "Delete the old releases shown by the plan")]
        [switch]$Apply,

        [Parameter(Mandatory, ParameterSetName = 'ShowReleases',
            HelpMessage = "List the releases on the server, marking current and previous (read-only)")]
        [switch]$ShowReleases,

        [Parameter(Mandatory, ParameterSetName = 'RollbackPlan',
            HelpMessage = "Release to go back to: 'previous' or the exact name shown by -ShowReleases")]
        [Parameter(Mandatory, ParameterSetName = 'RollbackApply',
            HelpMessage = "Release to go back to: 'previous' or the exact name shown by -ShowReleases")]
        [string]$RollbackTo,

        [Parameter(Mandatory, ParameterSetName = 'PrunePlan',
            HelpMessage = "Delete old releases without deploying, with the releases.keep rules (ADR 0033)")]
        [Parameter(Mandatory, ParameterSetName = 'PruneApply',
            HelpMessage = "Delete old releases without deploying, with the releases.keep rules (ADR 0033)")]
        [switch]$PruneReleases,

        [Parameter(ParameterSetName = 'PrunePlan',
            HelpMessage = "Releases to keep (minimum 2), instead of releases.keep in publish.yaml")]
        [Parameter(ParameterSetName = 'PruneApply',
            HelpMessage = "Releases to keep (minimum 2), instead of releases.keep in publish.yaml")]
        [ValidateRange(2, [int]::MaxValue)]
        [int]$Keep,

        [Parameter(ParameterSetName = 'Apply',
            HelpMessage = "Skip the confirmation prompt for unattended/CI use (ADR 0002)")]
        [Parameter(ParameterSetName = 'RollbackApply',
            HelpMessage = "Skip the confirmation prompt for unattended/CI use (ADR 0002)")]
        [Parameter(ParameterSetName = 'PruneApply',
            HelpMessage = "Skip the confirmation prompt for unattended/CI use (ADR 0002)")]
        [switch]$AutoApprove,

        [Parameter(ParameterSetName = 'Apply',
            HelpMessage = "Deploy even if the plan reports blocking problems (ADR 0009)")]
        [switch]$Force,

        [Parameter(ParameterSetName = 'Apply',
            HelpMessage = "Deploy with uncommitted changes; the release is marked -dirty (ADR 0003)")]
        [switch]$AllowDirty,

        [Parameter(ParameterSetName = 'Apply',
            HelpMessage = "Env file selecting the environment (default .env). Its MACSS_DEPLOY_SSH_ALIAS names the target; the other keys reach the build")]
        [Parameter(ParameterSetName = 'Plan',
            HelpMessage = "Env file selecting the environment (default .env)")]
        [Parameter(ParameterSetName = 'ShowReleases',
            HelpMessage = "Env file selecting the environment (default .env)")]
        [Parameter(ParameterSetName = 'RollbackPlan',
            HelpMessage = "Env file selecting the environment (default .env)")]
        [Parameter(ParameterSetName = 'RollbackApply',
            HelpMessage = "Env file selecting the environment (default .env)")]
        [Parameter(ParameterSetName = 'PrunePlan',
            HelpMessage = "Env file selecting the environment (default .env)")]
        [Parameter(ParameterSetName = 'PruneApply',
            HelpMessage = "Env file selecting the environment (default .env)")]
        [string]$EnvFile = '.env'
    )

    begin {
        $ErrorActionPreference = 'Stop'
        Ensure-YamlModule
    }

    process {
        Show-MacssBanner -Title 'Publish-StaticWeb'
        $cwd = (Get-Location).Path

        if ($PSCmdlet.ParameterSetName -eq 'Init') {
            $publishYamlPath = Join-Path $cwd 'publish.yaml'
            if (Test-Path $publishYamlPath) {
                throw "Ya existe publish.yaml en $cwd. Elimínelo primero si desea regenerar la configuración."
            }
            if (-not (Test-Path (Join-Path $cwd 'package.json')) -and -not (Test-Path (Join-Path $cwd 'pubspec.yaml'))) {
                throw "No se encontró package.json ni pubspec.yaml en $cwd. Ejecute -Init en la carpeta del sitio."
            }
            $templatePath = Join-Path $PSScriptRoot '..\Resources\Publish-StaticWeb\templates\publish.yaml'
            Copy-Item -Path $templatePath -Destination $publishYamlPath
            Write-Host "  Creado: publish.yaml" -ForegroundColor Green

            foreach ($ef in @(
                @{ Name = '.env';            Label = 'default (dev/pre-prod)' },
                @{ Name = '.env.production'; Label = 'producción' }
            )) {
                $status = Add-EnvDeployKey -Path (Join-Path $cwd $ef.Name) -EnvLabel $ef.Label
                switch ($status) {
                    'created'  { Write-Host "  Creado: $($ef.Name) (con MACSS_DEPLOY_SSH_ALIAS=)" -ForegroundColor Green }
                    'appended' { Write-Host "  Actualizado: $($ef.Name) (+MACSS_DEPLOY_SSH_ALIAS=)" -ForegroundColor Green }
                    'exists'   { Write-Host "  Existe: $($ef.Name) (ya tiene MACSS_DEPLOY_SSH_ALIAS)" -ForegroundColor Yellow }
                }
            }

            # Los env files nombran el destino y llevan la configuración del build: no se versionan.
            $gitignorePath = Join-Path $cwd '.gitignore'
            $ignoreRules = @('.env', '.env.production', '.env.*', '!.env.example')
            $current = if (Test-Path $gitignorePath) { Get-Content $gitignorePath -Raw } else { '' }
            $toAdd = $ignoreRules | Where-Object { $current -notmatch ([regex]::Escape($_) + '(\r?\n|$)') }
            if ($toAdd) {
                Add-Content -Path $gitignorePath -Value ("`n" + ($toAdd -join "`n"))
                Write-Host "  Actualizado: .gitignore (+$($toAdd -join ', '))" -ForegroundColor Green
            }

            Write-Host ""
            Write-Host "  Próximos pasos:" -ForegroundColor Green
            Write-Host "    1. publish.yaml → port, build.command, build.output y routing" -ForegroundColor DarkGray
            Write-Host "    2. .env → MACSS_DEPLOY_SSH_ALIAS=<alias de ~/.ssh/config> y las variables del build" -ForegroundColor DarkGray
            Write-Host "    3. Publish-StaticWeb -Plan, y después -Apply" -ForegroundColor DarkGray
            Write-Host ""
            return
        }

        # ─── Configuración (común a -Plan y -Apply) ──────────
        $configResolution = Resolve-PublishConfigPath -ProjectRoot $cwd
        if (-not $configResolution.Path) {
            throw "No se encontró publish.yaml. Ejecute 'Publish-StaticWeb -Init' primero."
        }
        if ($configResolution.IsLegacy) {
            Deny-DeprecatedUsage -Cmdlet 'Publish-StaticWeb' -What 'deploy.yaml' `
                -UseInstead 'publish.yaml' -Since '6.0.0' `
                -Detail "Renombre el archivo: el contenido no cambia." -Reference 'ADR 0012'
        }
        $publishConfig = Get-Content $configResolution.Path -Raw | ConvertFrom-Yaml
        $config = Resolve-StaticWebConfig -ProjectRoot $cwd -PublishConfig $publishConfig

        $server = Resolve-DeployTargetFromEnv -ProjectRoot $cwd -EnvFile $EnvFile `
                      -LegacyServer $publishConfig.server -Cmdlet 'Publish-StaticWeb'

        # releases.keep (ADR 0033); -Keep lo reemplaza en -PruneReleases.
        $retention = if ($PSBoundParameters.ContainsKey('Keep')) { $Keep } else { Resolve-ReleaseRetention -PublishConfig $publishConfig }

        # ─── -ShowReleases y -RollbackTo (ADR 0026): no compilan ni miran el árbol git ─
        if ($PSCmdlet.ParameterSetName -in 'ShowReleases', 'RollbackPlan', 'RollbackApply') {
            return Invoke-StaticWebReleaseCommand -Mode $PSCmdlet.ParameterSetName -Config $config `
                -Server $server -EnvFile $EnvFile -RollbackTo $RollbackTo -AutoApprove:$AutoApprove `
                -ProjectRoot $cwd -Keep $retention
        }

        # ─── -PruneReleases (ADR 0033): solo borra releases viejos ─
        if ($PSCmdlet.ParameterSetName -in 'PrunePlan', 'PruneApply') {
            $pruneTarget = New-StaticWebPruneTarget -Config $config -Server $server -Ssh (Read-SSHConfig -HostAlias $server) -EnvFile $EnvFile
            $pruneResult = Invoke-ReleasePruneCommand -Mode $PSCmdlet.ParameterSetName -Target $pruneTarget -Keep $retention `
                -ProjectRoot $cwd -KeepFromParameter:($PSBoundParameters.ContainsKey('Keep')) -AutoApprove:$AutoApprove
            if ($PSCmdlet.ParameterSetName -eq 'PruneApply') { return $pruneResult }
            return
        }

        $envPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $cwd $EnvFile }
        $buildEnv = if (Test-Path -LiteralPath $envPath -PathType Leaf) { Get-StaticWebBuildEnv -Path $envPath } else { $null }

        # -Plan no se niega por un árbol sucio: lo muestra (ADR 0009). -Apply falla salvo -AllowDirty.
        $isApply = $PSCmdlet.ParameterSetName -eq 'Apply'
        $identity = if ($isApply) {
            Resolve-ReleaseIdentity -ProjectRoot $cwd -Version $config.Version -AllowDirty:$AllowDirty -Artifact 'El sitio'
        } else {
            Resolve-ReleaseIdentity -ProjectRoot $cwd -Version $config.Version -Lenient -Artifact 'El sitio'
        }
        $release = $identity.ReleaseId

        $ssh = Read-SSHConfig -HostAlias $server
        $remoteWebRoot = '/var/www'

        # NB: $deployPlan y no $plan, que aliasea el switch -Plan (las variables no distinguen mayúsculas).
        $deployPlan = Get-StaticWebPlan -Config $config -Identity $identity -Server $server `
            -User $ssh.User -IP $ssh.HostName -SshPort $ssh.Port -PrivateKeyPath $ssh.IdentityFile `
            -RemoteWebRoot $remoteWebRoot -BuildEnv $buildEnv
        $pruneTarget = New-StaticWebPruneTarget -Config $config -Server $server -Ssh $ssh -EnvFile $EnvFile
        Add-ReleasePrunePlanSection -Plan $deployPlan -Target $pruneTarget -Keep $retention -Release $release

        if (-not $isApply) {
            Write-Host "  Modo: SOLO REPORTE (no se realizarán cambios)" -ForegroundColor Yellow
            Show-DeployPlan -Plan $deployPlan
            $reportPath = Save-DeployPlan -Plan $deployPlan -ProjectRoot $cwd
            Write-Host "  Reporte del plan: $reportPath" -ForegroundColor DarkGray
            Write-Host ""
            return
        }

        Show-DeployPlan -Plan $deployPlan

        $blockers = @(Get-DeployPlanBlocker -Plan $deployPlan)
        if ($blockers.Count -gt 0) {
            if (-not $Force) {
                throw ("El plan reporta $($blockers.Count) problema(s) que harán fallar el deploy:`n" +
                    "  - " + ($blockers -join "`n  - ") + "`n" +
                    "Corrija el problema o repita con -Force para desplegar de todos modos.")
            }
            Write-Warning "Continuando pese a $($blockers.Count) problema(s) del plan (-Force)."
        }

        if (-not (Confirm-MacssChange -Action "Publicar $($config.Name) $release en '$server' (puerto $($config.Port))" -AutoApprove:$AutoApprove)) {
            Write-Host "  Apply cancelado." -ForegroundColor Yellow
            return
        }

        # ─── Build ──────────────────────────────────────────
        $outputPath = Join-Path $cwd $config.BuildOutput
        if (Test-Path -LiteralPath $outputPath) {
            Write-Host "  Limpiando salida anterior: $($config.BuildOutput)/" -ForegroundColor Yellow
            Remove-Item -LiteralPath $outputPath -Recurse -Force
        }
        Write-Host "  Compilando: $($config.BuildCommand)" -ForegroundColor Cyan
        Invoke-StaticWebBuild -ProjectRoot $cwd -Command $config.BuildCommand -BuildEnv $buildEnv
        if (-not (Test-Path -LiteralPath (Join-Path $outputPath 'index.html'))) {
            throw "El build terminó bien pero $($config.BuildOutput)/index.html no existe. Revise build.output en publish.yaml."
        }
        New-StaticWebManifest -OutputPath $outputPath -Name $config.Name -Version $config.Version -ReleaseId $release | Out-Null

        $archiveName = "$($config.Name)_web_$release.tar.gz"
        $localArchive = Join-Path ([IO.Path]::GetTempPath()) $archiveName
        $remoteArchive = "/tmp/$archiveName"
        New-StaticWebArchive -OutputPath $outputPath -Destination $localArchive
        $sizeMb = [math]::Round((Get-Item $localArchive).Length / 1MB, 1)
        Write-Host "  Paquete: $archiveName ($sizeMb MB)" -ForegroundColor Green

        try {
            Write-Host "  Subiendo a $($ssh.HostName)..." -ForegroundColor Cyan
            Invoke-RemoteCopy -LocalPath $localArchive -RemotePath $remoteArchive `
                -User $ssh.User -IP $ssh.HostName -Port $ssh.Port -KeyPath $ssh.IdentityFile `
                -Descripcion 'el paquete del sitio'

            Write-Host "  Instalando $release..." -ForegroundColor Cyan
            $installScript = Get-ReleaseScript -ScriptName 'Install-StaticWeb.sh' -Placeholders @{
                '__NAME__'     = $config.Name
                '__RELEASE__'  = $release
                '__WEB_ROOT__' = $remoteWebRoot
                '__ARCHIVE__'  = $remoteArchive
                '__MANIFEST__' = $script:StaticWebManifestName
                '__ACTOR__'    = (Get-MacssActor)
            }
            $exitCode = Invoke-RemoteScript -ScriptContent $installScript -User $ssh.User -IP $ssh.HostName `
                -Port $ssh.Port -KeyPath $ssh.IdentityFile -ScriptPrefix 'psdevops_install_staticweb_'
            if ($exitCode -ne 0) { throw "La instalación falló con código $exitCode. Revise la salida anterior." }

            Write-Host "  Verificando configuración nginx..." -ForegroundColor Cyan
            $nginxScript = Get-BashScript -ScriptName 'Configure-NginxSite.sh' -Placeholders @{
                '__NAME__'    = $config.Name
                '__PORT__'    = "$($config.Port)"
                '__ROUTING__' = $config.Routing
                '__CMDLET__'  = 'Publish-StaticWeb'
            }
            $exitCode = Invoke-RemoteScript -ScriptContent $nginxScript -User $ssh.User -IP $ssh.HostName `
                -Port $ssh.Port -KeyPath $ssh.IdentityFile -ScriptPrefix 'psdevops_nginx_staticweb_'
            if ($exitCode -ne 0) { throw "La configuración de nginx falló con código $exitCode." }

            Write-Host "  Verificando lo que se sirve..." -ForegroundColor Cyan
            $check = Invoke-WebVerification -Port $config.Port -ExpectedVersion $config.Version `
                -ExpectedRelease $release -VersionPath $script:StaticWebManifestName `
                -User $ssh.User -IP $ssh.HostName -SshPort $ssh.Port -KeyPath $ssh.IdentityFile
            switch ($check.Level) {
                'ok'   { Write-Host "  OK: $($check.Text)" -ForegroundColor Green }
                'warn' { Write-Host "  AVISO: $($check.Text)" -ForegroundColor Yellow }
                default {
                    Write-Host "  FALLO: $($check.Text)" -ForegroundColor Red
                    throw ("El release se instaló pero la verificación falló: $($check.Text). " +
                           "Revise el 'root' del site de nginx y el symlink 'current'.")
                }
            }

            # Solo después de verificar; un fallo aquí es un aviso, no tira el despliegue (ADR 0033).
            Invoke-PostDeployPrune -Target $pruneTarget -Keep $retention -Release $release | Out-Null

            Write-Host ""
            Write-Host "  Publicado: $($config.Name) $release" -ForegroundColor Green
            Write-Host "  Release:   $remoteWebRoot/$($config.Name)/releases/$release" -ForegroundColor White
            Write-Host "  Nginx:     puerto $($config.Port)" -ForegroundColor White
            Write-Host ""
        }
        finally {
            Remove-Item -LiteralPath $localArchive -ErrorAction SilentlyContinue
        }
    }
}
