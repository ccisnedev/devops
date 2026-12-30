<#
.SYNOPSIS
Despliega una API Dart (shelf) a un servidor Linux remoto vía SSH.

.DESCRIPTION
El cmdlet `Publish-DartApi` despliega una API Dart igual que `Publish-NodeApi` despliega una de
Node, pero en vez de empaquetar fuentes compila un binario nativo en la máquina local:
- Lee `name` y `version` de `pubspec.yaml` (single source of truth). `publish.yaml` puede
  sobrescribir el nombre con `name:` (útil si el paquete lleva mayúsculas).
- Lee la configuración de despliegue de `publish.yaml`.
- Compila con `dart pub get` + `dart compile exe` para Linux x64, de forma cruzada desde
  Windows, macOS o Linux (requiere Dart >= 3.8). Compila en el sitio, así que las dependencias
  por ruta (`path: ../shared_pkg`) funcionan. El servidor no necesita el SDK de Dart.
- Sube un tar.gz con `bin/server` y el env file como `.env` (sin las claves MACSS_DEPLOY_*).
- Usa releases versionados (`releases/<versión>+<sha>`) con symlink `current` para rollback fácil.
- Con `releases.keep: N` en publish.yaml, después de un despliegue con healthcheck OK se borran
  los releases más viejos hasta que queden N (ADR 0033). -PruneReleases hace lo mismo sin
  desplegar.
- Soporta pm2 (default) y systemd. pm2 arranca el binario sin intérprete, con el directorio de
  trabajo en `current`: la app lee su `.env` del directorio de trabajo.
- Verifica `http://127.0.0.1:<PORT><basePath>/health` tras arrancar, con `health.retries` y
  `health.interval` de publish.yaml.

Se debe ejecutar desde la raíz del proyecto donde existen:
  - pubspec.yaml   (name, version)
  - publish.yaml   (runtime, health, api — generar con -Init)
  - el env file    (.env por defecto; -EnvFile .env.production para producción). Se copia al
                    servidor como .env, salvo que '.env' se declare en runtime.sharedPaths
                    (ADR 0014): entonces la configuración vive en el servidor y el release la
                    enlaza. Con pm2 sin ecosystem el servidor lo carga con bash: un valor con
                    espacios o caracteres de shell va entre comillas simples
                    (CLAVE='valor con espacios'). -Plan lo marca como bloqueante y -Apply y
                    -PushShared no suben nada; los mensajes dicen línea y clave, nunca el valor.

El destino sale de MACSS_DEPLOY_SSH_ALIAS en el env file (ADR 0004) o del entorno del proceso.

.PARAMETER Init
Genera los archivos de configuración (publish.yaml y los env files .env y .env.production, si
faltan) en el directorio actual. Requiere pubspec.yaml.

.PARAMETER Plan
Muestra lo que haría -Apply sin cambiar nada: versión del SDK de Dart, destino, identificador de
release, URL de health y estado del servidor (release actual, si la nueva ya existe, servicio).

.PARAMETER Apply
Compila, empaqueta, sube e instala la release, reinicia el proceso y verifica el health. Pide
confirmación salvo con -AutoApprove. Si el health falla, el cmdlet falla y deja la release nueva
activa (como Publish-NodeApi): el mensaje indica cómo ver los logs.

.PARAMETER AutoApprove
Omite la confirmación, para uso desatendido o de CI (ADR 0002).

.PARAMETER AllowDirty
Permite desplegar con cambios sin commitear. El binario se compila de lo que hay en disco, así
que la release se marca con '-dirty' en vez de fallar.

.PARAMETER PushShared
Sube (reemplazo limpio) los runtime.sharedPaths locales al servidor. Modo propio, separado de
-Apply. Confirma mostrando el destino; -AutoApprove para uso desatendido.

.PARAMETER EnvFile
Env file que selecciona el entorno (default .env). Su MACSS_DEPLOY_SSH_ALIAS nombra el destino y
su PORT el puerto. Producción es explícita: -EnvFile .env.production.

.PARAMETER PruneReleases
Borra los releases viejos sin desplegar, con las reglas de releases.keep (ADR 0033): nunca
current, previous ni uno que use un proceso (su directorio, un archivo abierto, pm2 aunque esté
detenido, la unidad de systemd). Sin -Apply solo muestra qué borraría y cuánto libera. No
compila, no sube nada ni reinicia procesos.

.PARAMETER Keep
Con -PruneReleases: cuántos releases conservar (mínimo 2), en lugar del releases.keep de
publish.yaml.

.EXAMPLE
Publish-DartApi -Init

Genera publish.yaml, .env y .env.production en el directorio del proyecto Dart.

.EXAMPLE
Publish-DartApi -Plan -EnvFile .env.production

Muestra lo que haría un despliegue a producción sin realizarlo.

.EXAMPLE
Publish-DartApi -Apply -EnvFile .env.production -AutoApprove

Compila, sube y despliega la API al servidor de .env.production sin pedir confirmación.

.EXAMPLE
Publish-DartApi -EnvFile .env.production -PruneReleases

Muestra qué releases borraría la retención y cuánto espacio libera; con -Apply los borra.

.NOTES
Autor: @ccisnedev
Requiere:
  - Dart SDK >= 3.8 en la máquina que despliega (compilación cruzada a Linux)
  - Configuración del host en ~/.ssh/config (Host, HostName, User, Port, IdentityFile)
  - pm2 en el servidor (o systemd, según publish.yaml). No requiere Dart en el servidor.
  - Módulo powershell-yaml para parseo de publish.yaml
  - tar en la máquina local (incluido en Windows 10+, macOS y Linux)
#>
function Publish-DartApi {

    [CmdletBinding(DefaultParameterSetName = 'Apply')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Init',
            HelpMessage = "Generate configuration files (publish.yaml, .env and .env.production)")]
        [switch]$Init,

        [Parameter(Mandatory, ParameterSetName = 'Plan',
            HelpMessage = "Dry-run: show what -Apply would do, without making changes")]
        [Parameter(ParameterSetName = 'PrunePlan',
            HelpMessage = "Show which releases would be deleted, without deleting (the default for -PruneReleases)")]
        [switch]$Plan,

        [Parameter(Mandatory, ParameterSetName = 'Apply',
            HelpMessage = "Build the binary and execute the deployment to the remote server")]
        [Parameter(Mandatory, ParameterSetName = 'PruneApply',
            HelpMessage = "Delete the old releases shown by the plan")]
        [switch]$Apply,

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
        [Parameter(ParameterSetName = 'PushShared',
            HelpMessage = "Skip the confirmation prompt for unattended/CI use (ADR 0002)")]
        [Parameter(ParameterSetName = 'PruneApply',
            HelpMessage = "Skip the confirmation prompt for unattended/CI use (ADR 0002)")]
        [switch]$AutoApprove,

        [Parameter(ParameterSetName = 'Apply',
            HelpMessage = "Allow deploying a dirty worktree (compiles the working dir, tags -dirty)")]
        [switch]$AllowDirty,

        [Parameter(Mandatory, ParameterSetName = 'PushShared',
            HelpMessage = "Sube (reemplazo limpio) los runtime.sharedPaths locales al servidor. Modo propio, separado de -Apply. Confirma mostrando destino; -AutoApprove para desatendido.")]
        [switch]$PushShared,

        [Parameter(ParameterSetName = 'Apply',
            HelpMessage = "Env file selecting the environment (default .env). Its MACSS_DEPLOY_SSH_ALIAS names the target; prod is explicit: -EnvFile .env.production")]
        [Parameter(ParameterSetName = 'Plan',
            HelpMessage = "Env file selecting the environment (default .env). Its MACSS_DEPLOY_SSH_ALIAS names the target.")]
        [Parameter(ParameterSetName = 'PushShared',
            HelpMessage = "Env file selecting the environment (default .env). Its MACSS_DEPLOY_SSH_ALIAS names the target.")]
        [Parameter(ParameterSetName = 'PrunePlan',
            HelpMessage = "Env file selecting the environment (default .env). Its MACSS_DEPLOY_SSH_ALIAS names the target.")]
        [Parameter(ParameterSetName = 'PruneApply',
            HelpMessage = "Env file selecting the environment (default .env). Its MACSS_DEPLOY_SSH_ALIAS names the target.")]
        [string]$EnvFile = '.env'
    )

    begin {
        $ErrorActionPreference = 'Stop'
    }

    process {
        Show-MacssBanner -Title 'Publish-DartApi'

        # ─── -PruneReleases (ADR 0033): solo borra releases viejos ─
        if ($PSCmdlet.ParameterSetName -in 'PrunePlan', 'PruneApply') {
            Ensure-YamlModule
            return Invoke-ApiPruneCommand -Cmdlet 'Publish-DartApi' -Mode $PSCmdlet.ParameterSetName `
                -ProjectRoot (Get-Location).Path -EnvFile $EnvFile -Keep $(if ($PSBoundParameters.ContainsKey('Keep')) { $Keep } else { 0 }) `
                -AutoApprove:$AutoApprove
        }

        switch ($PSCmdlet.ParameterSetName) {

            # ═══════════════════════════════════════════════════
            # INIT — Generar publish.yaml y los env files
            # ═══════════════════════════════════════════════════
            'Init' {
                $cwd = (Get-Location).Path

                $pubspecPath = Join-Path $cwd 'pubspec.yaml'
                if (-not (Test-Path $pubspecPath)) {
                    throw "No se encontró pubspec.yaml en $cwd. Ejecute este cmdlet dentro de un proyecto Dart."
                }

                $publishYamlPath = Join-Path $cwd 'publish.yaml'
                if (Test-Path $publishYamlPath) {
                    throw "Ya existe publish.yaml en $cwd. Elimínelo primero si desea regenerar la configuración."
                }

                $pubspec = Read-DartPubspec -Path $pubspecPath
                Write-Host "  Proyecto:  $($pubspec.Name)" -ForegroundColor Cyan
                Write-Host "  Versión:   $($pubspec.BaseVersion)" -ForegroundColor Cyan
                Write-Host ""

                $templatePath = Join-Path $PSScriptRoot "..\Resources\Publish-DartApi\templates\publish.yaml"
                if (-not (Test-Path $templatePath)) {
                    throw "Template no encontrado: $templatePath"
                }
                Copy-Item -Path $templatePath -Destination $publishYamlPath
                Write-Host "  Creado: publish.yaml (pm2, bin/server.dart)" -ForegroundColor Green

                # Env files (ADR 0004): cada uno lleva su propio destino. .env es el entorno por
                # defecto (dev/pre-prod); .env.production es prod, que siempre se elige explícito.
                foreach ($ef in @(
                    @{ Name = '.env';            Label = 'default (dev/pre-prod)' },
                    @{ Name = '.env.production'; Label = 'producción' }
                )) {
                    $efPath = Join-Path $cwd $ef.Name
                    $status = Add-EnvDeployKey -Path $efPath -EnvLabel $ef.Label -PortDefault
                    switch ($status) {
                        'created'  { Write-Host "  Creado: $($ef.Name) (con MACSS_DEPLOY_SSH_ALIAS= y PORT)" -ForegroundColor Green }
                        'appended' { Write-Host "  Actualizado: $($ef.Name) (+MACSS_DEPLOY_SSH_ALIAS=)" -ForegroundColor Green }
                        'exists'   { Write-Host "  Existe: $($ef.Name) (ya tiene MACSS_DEPLOY_SSH_ALIAS)" -ForegroundColor Yellow }
                    }
                }

                # Gitignorar los env files (patrón .env*, excepto ejemplos)
                $gitignorePath = Join-Path $cwd '.gitignore'
                $ignoreRules = @('.env', '.env.production', '.env.*', '!.env.example')
                if (Test-Path $gitignorePath) {
                    $gitignoreContent = Get-Content $gitignorePath -Raw
                    $toAdd = $ignoreRules | Where-Object { $gitignoreContent -notmatch ([regex]::Escape($_) + '(\r?\n|$)') }
                    if ($toAdd) {
                        Add-Content -Path $gitignorePath -Value ("`n" + ($toAdd -join "`n"))
                        Write-Host "  Actualizado: .gitignore (+$($toAdd -join ', '))" -ForegroundColor Green
                    }
                } else {
                    Set-Content -Path $gitignorePath -Value (($ignoreRules -join "`n") + "`n") -Encoding UTF8
                    Write-Host "  Creado: .gitignore" -ForegroundColor Green
                }

                Write-Host ""
                Write-Host "  Configuración creada. Próximos pasos:" -ForegroundColor Green
                Write-Host "    1. Edite .env → MACSS_DEPLOY_SSH_ALIAS=<su alias de ~/.ssh/config> + variables del entorno dev/pre-prod" -ForegroundColor DarkGray
                Write-Host "    2. Edite .env.production → MACSS_DEPLOY_SSH_ALIAS=<alias prod> + variables de producción" -ForegroundColor DarkGray
                Write-Host "    3. Declare api.basePath en publish.yaml si la API cuelga de un prefijo (ej. /api)" -ForegroundColor DarkGray
                Write-Host "    4. Plan:   Publish-DartApi -Plan -EnvFile .env.production" -ForegroundColor DarkGray
                Write-Host "       Deploy: Publish-DartApi -Apply -EnvFile .env.production" -ForegroundColor DarkGray
                Write-Host ""
            }

            # ═══════════════════════════════════════════════════
            # APPLY — Compilar y desplegar
            # ═══════════════════════════════════════════════════
            'Apply' {
                $cwd = (Get-Location).Path
                Ensure-YamlModule

                # ─── 0. Validaciones ─────────────────────────
                $publishYamlPath = Join-Path $cwd 'publish.yaml'
                $pubspecPath = Join-Path $cwd 'pubspec.yaml'
                $envProdPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $cwd $EnvFile }

                if (-not (Test-Path $publishYamlPath)) {
                    throw "No se encontró publish.yaml. Ejecute 'Publish-DartApi -Init' primero."
                }
                if (-not (Test-Path $pubspecPath)) {
                    throw "No se encontró pubspec.yaml en $cwd."
                }

                # ─── 1. Leer configuración ───────────────────
                $deployConfig = (Get-Content $publishYamlPath -Raw) | ConvertFrom-Yaml
                $pubspec = Read-DartPubspec -Path $pubspecPath
                $cfg = Resolve-DartApiConfig -PublishConfig $deployConfig -Pubspec $pubspec
                $retention = Resolve-ReleaseRetention -PublishConfig $deployConfig   # releases.keep (ADR 0033)

                $appName = $cfg.Name
                $appVersion = $cfg.Version
                $entrypoint = $cfg.Entrypoint
                $processManager = $cfg.ProcessManager
                $apiBasePath = $cfg.BasePath
                if ($cfg.NameHasUppercase -and -not $cfg.NameFromOverride) {
                    Write-Warning "El nombre '$appName' lleva mayúsculas: el proceso y el directorio del servidor las conservarán. Declare 'name: $($appName.ToLowerInvariant())' en publish.yaml para fijarlo en minúsculas."
                }

                # El .env como sharedPath (ADR 0014): la configuración de runtime vive en el
                # servidor y el release la enlaza. Opt-in por proyecto.
                $envEsShared = ('.env' -in @($cfg.SharedPaths))

                if (-not (Test-Path $envProdPath)) {
                    if (-not $envEsShared) {
                        throw "No se encontró el env file '$EnvFile' en $cwd. Sin él, la configuración de runtime " +
                              "no tiene de dónde salir: declare '.env' en runtime.sharedPaths (ADR 0014) para que " +
                              "viva en el servidor, o ejecute 'Publish-DartApi -Init'."
                    }
                    if (-not "$($env:MACSS_DEPLOY_SSH_ALIAS)".Trim()) {
                        throw "No se encontró el env file '$EnvFile' en $cwd ni MACSS_DEPLOY_SSH_ALIAS en el entorno. " +
                              "Sin uno de los dos no hay destino de despliegue."
                    }
                }
                # El env file que bash va a cargar (issue #151): antes de compilar o subir nada.
                if (-not $envEsShared) {
                    Assert-EnvFileBashSafe -EnvPath $envProdPath -EnvFile $EnvFile -Cmdlet 'Publish-DartApi' `
                        -ProcessManager $processManager -GeneratesEcosystem ([bool]($cfg.RuntimeEnv -or $cfg.Processes))
                }

                # ─── 2. SDK de Dart: compuerta antes de pedir confirmación ───
                # Un SDK < 3.8 no compila para Linux desde este equipo: fallar aquí, antes del
                # resumen, evita confirmar un despliegue que no puede terminar.
                $sdk = Get-DartSdkStatus
                if (-not $sdk.Ok) {
                    throw "No se puede compilar la API para Linux: $($sdk.Text)"
                }

                # ─── 3. Identidad de release: v{version}+{shortSha} ───
                $identity = Resolve-DartReleaseIdentity -ProjectRoot $cwd -Version $appVersion -AllowDirty:$AllowDirty
                $release = $identity.ReleaseId
                $gitSha = $identity.GitSha

                # ─── 4. env file (PORT + destino) ───
                if ($envEsShared) {
                    # Con el .env en shared/ el puerto sale del servidor (issue #83): la app lee
                    # PORT de ahí. Aquí solo se recoge lo que declare el archivo local.
                    $puertoLocal = if (Test-Path $envProdPath) {
                        "$((Read-DotEnv -Path $envProdPath -DefaultPort 8080).Env['PORT'])"
                    } else { '' }
                    $port = 0
                } else {
                    $envConfig = Read-DotEnv -Path $envProdPath -DefaultPort 8080
                    $port = $envConfig.Port
                }
                $server = Resolve-DeployTargetFromEnv -ProjectRoot $cwd -EnvFile $EnvFile -Cmdlet 'Publish-DartApi'
                if ($server -eq 'your-ssh-alias') {
                    throw "El env file contiene el valor de ejemplo 'your-ssh-alias'. Cambie MACSS_DEPLOY_SSH_ALIAS por el alias SSH real de su servidor."
                }

                # ─── 5. SSH Config ───────────────────────────
                $sshConfig = Read-SSHConfig -HostAlias $server
                $user = $sshConfig.User
                $ip = $sshConfig.HostName
                $sshPort = $sshConfig.Port
                $privateKeyPath = $sshConfig.IdentityFile

                # ─── Constantes remotas ──────────────────────
                $remoteRoot = '/opt/app'
                $releaseDir = "$remoteRoot/$appName/releases/$release"
                $currentLink = "$remoteRoot/$appName/current"
                $binaryRelPath = 'bin/server'
                $entryPath = "$currentLink/$binaryRelPath"
                $workingDir = $currentLink
                $envPathRemote = "$currentLink/.env"
                $tarballName = "${appName}-${release}.tar.gz"
                $remoteTarball = "/tmp/$tarballName"

                # ─── Contrato de configuración y puerto (issues #79 y #83) ───
                if ($envEsShared) {
                    $contrato = Test-EnvContractOrThrow -SharedEnvPath "$remoteRoot/$appName/shared/.env" `
                                                        -ExamplePath (Join-Path $cwd '.env.example') `
                                                        -User $user -IP $ip -SshPort $sshPort `
                                                        -KeyPath $privateKeyPath -ValueKeys @('PORT')

                    $resPuerto = Resolve-NodeApiPort -LocalPort $puertoLocal `
                                                     -ServerPort "$($contrato.Values['PORT'])" `
                                                     -EnvFile $EnvFile
                    if ($resPuerto.Level -eq 'error') {
                        throw ("No se puede determinar el puerto de la API: " + $resPuerto.Text)
                    }
                    $port = $resPuerto.Port
                }

                $healthUrl = "http://127.0.0.1:$port$apiBasePath/health"

                Write-Host "  Proyecto:   $appName" -ForegroundColor Cyan
                Write-Host "  Release:    $release" -ForegroundColor Cyan
                Write-Host "  Runtime:    binario nativo linux/x64 ($entrypoint → $binaryRelPath)" -ForegroundColor Cyan
                Write-Host "  SDK:        $($sdk.Text)" -ForegroundColor Cyan
                if (@($cfg.SharedPaths).Count -gt 0) {
                    Write-Host "  Shared:     $(@($cfg.SharedPaths) -join ', ') (symlink desde shared/, no versionado)" -ForegroundColor Cyan
                }
                if ($envEsShared) {
                    Write-Host "  Config:     shared/.env en el servidor (no se sube desde aquí)" -ForegroundColor Cyan
                }
                Write-Host "  Servidor:   $server" -ForegroundColor Cyan
                Write-Host "  Proceso:    $processManager" -ForegroundColor Cyan
                Write-Host "  Puerto:     $port" -ForegroundColor Cyan
                if ($apiBasePath) {
                    Write-Host "  BasePath:   $apiBasePath" -ForegroundColor Cyan
                }
                Write-Host "  Health:     $healthUrl ($($cfg.HealthRetries) intentos cada $($cfg.HealthInterval)s)" -ForegroundColor Cyan
                if ($retention -ge 2) {
                    Write-Host "  Retención:  conservar $retention releases; los que sobran se borran después del healthcheck" -ForegroundColor Cyan
                }
                Write-Host ""

                # ─── Confirmation (ADR 0002): the summary above is the plan; confirm before applying. ───
                if (-not (Confirm-MacssChange -Action "Deploy $appName $release to '$server' ($processManager)" -AutoApprove:$AutoApprove)) {
                    Write-Host "  Apply cancelled." -ForegroundColor Yellow
                    return
                }

                # ─── 6. Compilar y empaquetar ────────────────
                $localTarball = Join-Path ([System.IO.Path]::GetTempPath()) $tarballName
                $buildDir = Join-Path ([System.IO.Path]::GetTempPath()) "psdevops_dartbuild_$([guid]::NewGuid().ToString('N'))"
                $localBinary = Join-Path $buildDir 'bin/server'

                try {
                    Write-Host "  Compilando localmente..." -ForegroundColor Cyan
                    Invoke-DartApiCompile -ProjectRoot $cwd -Entrypoint $entrypoint -OutputPath $localBinary -AppVersion $appVersion
                    $binSize = [math]::Round((Get-Item $localBinary).Length / 1MB, 1)
                    Write-Host "    Binario linux/x64 listo ($binSize MB, ELF verificado)" -ForegroundColor Green

                    # El env va dentro del tarball, salvo que sea un sharedPath (issue #79):
                    # entonces vive en el servidor y subirlo desde aquí volvería a atar la
                    # configuración de producción a esta máquina.
                    Write-Host "  Empaquetando artefactos..." -ForegroundColor Cyan
                    $envLines = if ($envEsShared) { $null } else { @(Get-Content $envProdPath) }
                    New-DartApiPackage -BinaryPath $localBinary -OutTarball $localTarball -EnvLines $envLines
                    $tarSize = [math]::Round((Get-Item $localTarball).Length / 1MB, 1)
                    Write-Host "  Tarball: $tarballName ($tarSize MB)" -ForegroundColor Green
                    if ($envEsShared) {
                        Write-Host "    .env: sharedPath, se enlaza desde shared/ (no se incluye)" -ForegroundColor Cyan
                    } else {
                        Write-Host "    $EnvFile incluido como .env (LF, sin MACSS_DEPLOY_*)" -ForegroundColor Green
                    }

                    # ─── 7. Subir ────────────────────────────
                    Write-Host "  Subiendo archivos a $ip..." -ForegroundColor Cyan
                    Invoke-RemoteCopy -LocalPath $localTarball -RemotePath $remoteTarball `
                                      -User $user -IP $ip -Port $sshPort -KeyPath $privateKeyPath `
                                      -Descripcion 'el tarball del release'
                    Write-Host "    Tarball subido" -ForegroundColor Green

                    # ─── 7b. Ecosystem pm2 generado (ADR 0005: config-as-data) ───
                    # Opt-in, igual que en Node: solo con runtime.env o runtime.processes. Cada
                    # app lleva 'interpreter: none' (es un binario) y cwd = current.
                    if ($processManager -eq 'pm2' -and ($cfg.RuntimeEnv -or $cfg.Processes)) {
                        $ecoJson = New-Pm2EcosystemJson -AppName $appName -Entrypoint $binaryRelPath `
                            -RuntimeEnv $cfg.RuntimeEnv -Processes $cfg.Processes `
                            -Restart $cfg.Restart -RestartDelaySec $cfg.RestartDelaySec `
                            -WorkingDir $workingDir -Interpreter 'none'
                        $tmpEcoPath = New-UnixTempFile -Content $ecoJson -Prefix "psdevops_eco_"
                        Invoke-RemoteCopy -LocalPath $tmpEcoPath -RemotePath "/tmp/${appName}.ecosystem.json" `
                                          -User $user -IP $ip -Port $sshPort -KeyPath $privateKeyPath `
                                          -Descripcion 'el ecosystem.config.json generado'
                        Write-Host "    ecosystem.config.json generado (interpreter none, config-as-data)" -ForegroundColor Green
                    }

                    # ─── 8. Instalar release ─────────────────
                    Write-Host "  Instalando release $release..." -ForegroundColor Cyan

                    # Con Release-Lib.sh antepuesto, como Publish-NodeApi: bloqueo de la app e
                    # historial en <app>/.macss/history (ADR 0026).
                    $installScript = Get-ReleaseScript -ScriptName "Install-NodeApi.sh" -Placeholders @{
                        '__NAME__'            = $appName
                        '__VERSION__'         = $appVersion
                        '__REMOTE_ROOT__'     = $remoteRoot
                        '__NODE_VERSION__'    = 'none'
                        '__USER__'            = $user
                        '__USE_SUDO__'        = ($(if ($cfg.UseSudo) { '1' } else { '0' }))
                        '__ENTRYPOINT__'      = $binaryRelPath
                        '__RELEASE_ID__'      = $release
                        '__GIT_SHA__'         = $gitSha
                        '__SHARED_PATHS__'    = (@($cfg.SharedPaths) -join ' ')
                        '__EXECUTABLE__'      = '1'
                        '__ENV_IN_TARBALL__'  = ($(if ($envEsShared) { '0' } else { '1' }))
                        '__CMDLET__'          = 'Publish-DartApi'
                        '__ACTOR__'           = (Get-MacssActor)
                        '__PROCESS_MANAGER__' = $processManager
                    }

                    $exitCode = Invoke-RemoteScript -ScriptContent $installScript `
                                                    -User $user -IP $ip -Port $sshPort `
                                                    -KeyPath $privateKeyPath `
                                                    -ScriptPrefix "psdevops_install_dartapi_"
                    if ($exitCode -eq 9) {
                        throw "No se instaló: bash no puede cargar el .env del release (pm2 sin ecosystem lo carga con 'set -a; . .env'; la salida anterior dice la línea y la clave). 'current' no se movió. Corrija el archivo (en shared/, con -PushShared, si es un sharedPath) y repita."
                    }
                    if ($exitCode -eq 75) {
                        throw "No se instaló: otra operación (despliegue o rollback) está en curso en $remoteRoot/$appName. Espere a que termine y repita."
                    }
                    # Ecosystem de pm2 sin cwd en 'current' (7) o que no se pudo evaluar (8), #148.
                    if ($exitCode -eq 7) {
                        throw "No se instaló: el ecosystem del release no declara un cwd dentro de $remoteRoot/$appName/current en cada app, o tiene el script en releases/ (la salida anterior dice cuál y cómo corregirlo). 'current' no se movió."
                    }
                    if ($exitCode -eq 8) {
                        throw "No se instaló: no se pudo evaluar el ecosystem del release para revisar el cwd de sus apps (la salida anterior dice por qué). 'current' no se movió."
                    }
                    if ($exitCode -ne 0) {
                        throw "Instalación falló con código $exitCode. Revise la salida anterior."
                    }

                    # ─── 9. Gestionar proceso ────────────────
                    Write-Host "  Configurando $processManager..." -ForegroundColor Cyan

                    $manageScript = Get-BashScript -ScriptName "Manage-NodeProcess.sh" -Placeholders @{
                        '__NAME__'            = $appName
                        '__PROCESS_MANAGER__' = $processManager
                        '__ENTRY_PATH__'      = $entryPath
                        '__WORKING_DIR__'     = $workingDir
                        '__ENV_FILE__'        = $envPathRemote
                        '__PORT__'            = $port.ToString()
                        '__USER__'            = $user
                        '__INTERPRETER__'     = 'none'
                    }

                    $exitCode = Invoke-RemoteScript -ScriptContent $manageScript `
                                                    -User $user -IP $ip -Port $sshPort `
                                                    -KeyPath $privateKeyPath `
                                                    -ScriptPrefix "psdevops_manage_dartapi_"
                    if ($exitCode -in 7, 8) {
                        throw "Configuración de ${processManager}: el ecosystem de current no pasó la revisión de cwd (#148; la salida anterior dice por qué). pm2 no se tocó: los procesos siguen corriendo el release anterior, aunque 'current' ya apunta al nuevo."
                    }
                    if ($exitCode -ne 0) {
                        throw "Configuración de $processManager falló con código $exitCode"
                    }

                    # ─── 10. Healthcheck ─────────────────────
                    Write-Host "  Verificando: $healthUrl" -ForegroundColor Cyan

                    $healthScript = Get-BashScript -ScriptName "Healthcheck.sh" -Placeholders @{
                        '__HEALTHURL__' = $healthUrl
                        '__RETRIES__'   = $cfg.HealthRetries.ToString()
                        '__INTERVAL__'  = $cfg.HealthInterval.ToString()
                    }

                    $exitCode = Invoke-RemoteScript -ScriptContent $healthScript `
                                                    -User $user -IP $ip -Port $sshPort `
                                                    -KeyPath $privateKeyPath `
                                                    -ScriptPrefix "psdevops_health_dartapi_"

                    if ($exitCode -ne 0) {
                        $logCmd = if ($processManager -eq 'pm2') {
                            "pm2 logs $appName --lines 50"
                        } else {
                            "journalctl -u $appName --no-pager -n 50"
                        }
                        throw "Healthcheck falló en $healthUrl. Revise logs con: ssh $user@$ip '$logCmd'"
                    }

                    # ─── 11. Retención (ADR 0033): solo con healthcheck OK; un fallo es un aviso ─
                    $pruneTarget = New-ApiPruneTarget -Cmdlet 'Publish-DartApi' -Name $appName -Entrypoint $binaryRelPath `
                        -ProcessManager $processManager -UseSudo $cfg.UseSudo -Server $server -EnvFile $EnvFile -Ssh $sshConfig
                    Invoke-PostDeployPrune -Target $pruneTarget -Keep $retention -Release $release | Out-Null

                    # ─── Éxito ───────────────────────────────
                    Write-Host ""
                    Write-Host "══════════════════════════════════════════════════" -ForegroundColor Green
                    Write-Host "  Deploy completado: $appName $release" -ForegroundColor Green
                    Write-Host "══════════════════════════════════════════════════" -ForegroundColor Green
                    Write-Host "  Servidor:  $ip" -ForegroundColor White
                    Write-Host "  Release:   $releaseDir" -ForegroundColor White
                    Write-Host "  Proceso:   $processManager" -ForegroundColor White
                    Write-Host "  Health:    $healthUrl" -ForegroundColor White
                    Write-Host "══════════════════════════════════════════════════" -ForegroundColor Green
                    Write-Host ""

                } finally {
                    # Limpiar archivos temporales locales (el tarball lleva el .env)
                    Remove-Item -LiteralPath $localTarball -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath $buildDir -Recurse -Force -ErrorAction SilentlyContinue
                    if ($tmpEcoPath) { Remove-Item -LiteralPath $tmpEcoPath -ErrorAction SilentlyContinue }
                }
            }

            # ═══════════════════════════════════════════════════
            # PLAN — Reporte pre-deploy (dry-run, ADR 0009)
            # ═══════════════════════════════════════════════════
            'Plan' {
                $cwd = (Get-Location).Path
                Ensure-YamlModule

                # ─── 0. Validaciones ─────────────────────────
                $publishYamlPath = Join-Path $cwd 'publish.yaml'
                $pubspecPath = Join-Path $cwd 'pubspec.yaml'
                $envProdPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $cwd $EnvFile }

                if (-not (Test-Path $pubspecPath)) {
                    throw "No se encontró pubspec.yaml en $cwd."
                }
                if (-not (Test-Path $publishYamlPath)) {
                    throw "No se encontró publish.yaml. Ejecute 'Publish-DartApi -Init' primero."
                }

                # ─── 1. Leer configuración (mismo cálculo que -Apply) ───
                $deployConfig = Get-Content $publishYamlPath -Raw | ConvertFrom-Yaml
                $pubspec = Read-DartPubspec -Path $pubspecPath
                $cfg = Resolve-DartApiConfig -PublishConfig $deployConfig -Pubspec $pubspec
                $retention = Resolve-ReleaseRetention -PublishConfig $deployConfig   # releases.keep (ADR 0033)

                $appName = $cfg.Name
                $processManager = $cfg.ProcessManager
                $apiBasePath = $cfg.BasePath

                $envEsSharedPlan = ('.env' -in @($cfg.SharedPaths))
                if (-not (Test-Path $envProdPath)) {
                    if (-not $envEsSharedPlan) {
                        throw "No se encontró el env file '$EnvFile' en $cwd. Sin él, la configuración de runtime " +
                              "no tiene de dónde salir: declare '.env' en runtime.sharedPaths (ADR 0014) para que " +
                              "viva en el servidor, o ejecute 'Publish-DartApi -Init'."
                    }
                    if (-not "$($env:MACSS_DEPLOY_SSH_ALIAS)".Trim()) {
                        throw "No se encontró el env file '$EnvFile' en $cwd ni MACSS_DEPLOY_SSH_ALIAS en el entorno. " +
                              "Sin uno de los dos no hay destino de despliegue."
                    }
                }

                # Un plan no se niega por un árbol sucio: lo muestra (ADR 0009).
                $identity = Resolve-DartReleaseIdentity -ProjectRoot $cwd -Version $cfg.Version -Lenient
                $release = $identity.ReleaseId

                if ($envEsSharedPlan) {
                    $puertoLocal = if (Test-Path $envProdPath) {
                        "$((Read-DotEnv -Path $envProdPath -DefaultPort 8080).Env['PORT'])"
                    } else { '' }
                    $port = 0   # sale del sondeo, como en -Apply
                } else {
                    $port = (Read-DotEnv -Path $envProdPath -DefaultPort 8080).Port
                }
                $server = Resolve-DeployTargetFromEnv -ProjectRoot $cwd -EnvFile $EnvFile -Cmdlet 'Publish-DartApi'
                if ($server -eq 'your-ssh-alias') {
                    throw "El env file contiene el valor de ejemplo 'your-ssh-alias'. Cambie MACSS_DEPLOY_SSH_ALIAS por el alias SSH real de su servidor."
                }

                $sshConfig = Read-SSHConfig -HostAlias $server
                $user = $sshConfig.User
                $ip = $sshConfig.HostName
                $sshPort = $sshConfig.Port
                $privateKeyPath = $sshConfig.IdentityFile

                $remoteRoot = '/opt/app'
                $sdk = Get-DartSdkStatus

                Write-Host "  Modo: SOLO REPORTE (no se realizarán cambios)" -ForegroundColor Yellow
                Write-Host ""
                Write-Host "  ─── Configuración local ───" -ForegroundColor Cyan
                Write-Host "  Proyecto:   $appName" -ForegroundColor White
                Write-Host "  Release:    $release$(if ($identity.Dirty) { '  (árbol sucio: -Apply exigirá -AllowDirty)' })" -ForegroundColor White
                Write-Host "  Runtime:    binario nativo linux/x64 ($($cfg.Entrypoint) → bin/server)" -ForegroundColor White
                if ($sdk.Ok) {
                    Write-Host "  SDK Dart:   OK: $($sdk.Text)" -ForegroundColor Green
                } else {
                    Write-Host "  SDK Dart:   BLOQUEANTE: $($sdk.Text)" -ForegroundColor Red
                    Write-Host "              -Apply no procederá hasta que el SDK pueda compilar para Linux." -ForegroundColor Red
                }
                Write-Host "  Servidor:   $server ($ip)" -ForegroundColor White
                Write-Host "  Proceso:    $processManager" -ForegroundColor White
                if (-not $envEsSharedPlan) {
                    Write-Host "  Puerto:     $port" -ForegroundColor White
                    Show-EnvFileBashCheck -EnvPath $envProdPath -EnvFile $EnvFile -ProcessManager $processManager `
                        -GeneratesEcosystem ([bool]($cfg.RuntimeEnv -or $cfg.Processes))
                }
                if ($apiBasePath) {
                    Write-Host "  BasePath:   $apiBasePath" -ForegroundColor White
                }
                Write-Host ""

                # ─── 2. Consultar estado del servidor ────────
                Write-Host "  ─── Estado del servidor ───" -ForegroundColor Cyan

                $envKeysBlock = if ($envEsSharedPlan) {
                    New-RemoteEnvKeysScript -SharedEnvPath "$remoteRoot/$appName/shared/.env" -ValueKeys @('PORT')
                } else { '' }

                $reportScript = New-DartApiPlanProbeScript -RemoteRoot $remoteRoot -AppName $appName `
                    -Release $release -ProcessManager $processManager `
                    -SharedPaths @($cfg.SharedPaths) -EnvKeysBlock $envKeysBlock

                $tmpLocal = New-UnixTempFile -Content $reportScript -Prefix "psdevops_report_dartapi_"
                try {
                    $remoteName = [IO.Path]::GetFileName($tmpLocal)
                    $remotePath = "/tmp/$remoteName"

                    Invoke-RemoteCopy -LocalPath $tmpLocal -RemotePath $remotePath `
                                      -User $user -IP $ip -Port $sshPort -KeyPath $privateKeyPath `
                                      -Descripcion 'el sondeo del plan'

                    $remoteCmd = "bash $remotePath ; rc=`$?; rm -f $remotePath; exit `$rc"
                    $output = & ssh -i $privateKeyPath -p $sshPort "$($user)@$($ip)" $remoteCmd 2>&1
                } finally {
                    Remove-Item -LiteralPath $tmpLocal -ErrorAction SilentlyContinue
                }

                $currentVersion = 'desconocido'
                $releaseStatus = 'desconocido'
                $serviceStatus = 'desconocido'
                $sharedStatuses = @{}
                foreach ($line in $output) {
                    if ($line -match '^CURRENT:(.+)$') { $currentVersion = $Matches[1] }
                    if ($line -match '^RELEASE:(.+)$') { $releaseStatus = $Matches[1] }
                    if ($line -match '^SERVICE:(.+)$') { $serviceStatus = $Matches[1] }
                    if ($line -match '^SHARED:(.+):(missing|empty|ok)$') { $sharedStatuses[$Matches[1]] = $Matches[2] }
                }

                if ($currentVersion -eq 'none') {
                    Write-Host "  Current:    (primer deploy)" -ForegroundColor Yellow
                } else {
                    Write-Host "  Current:    $currentVersion" -ForegroundColor White
                }

                if ($releaseStatus -eq 'exists') {
                    Write-Host "  Release:    $release ya existe (se sobreescribirá)" -ForegroundColor Yellow
                } else {
                    Write-Host "  Release:    $release (nueva)" -ForegroundColor Green
                }

                $estadoServicio = ConvertTo-NodeServiceState -Status $serviceStatus -ProcessManager $processManager
                $colorServicio = switch ($estadoServicio.Level) {
                    'ok'    { 'White' }
                    'info'  { 'White' }
                    'warn'  { 'Yellow' }
                    default { 'Red' }
                }
                Write-Host "  Servicio:   $($estadoServicio.Text)" -ForegroundColor $colorServicio

                if (@($cfg.SharedPaths).Count -gt 0) {
                    Write-Host ""
                    Write-Host "  ─── sharedPaths (runtime.sharedPaths) ───" -ForegroundColor Cyan
                    foreach ($sp in @($cfg.SharedPaths)) {
                        switch ($sharedStatuses[$sp]) {
                            'ok'      { Write-Host "  ${sp}: OK (presente en shared/)" -ForegroundColor Green }
                            'empty'   { Write-Host "  ${sp}: VACÍO -> corre 'Publish-DartApi -PushShared'" -ForegroundColor Red }
                            'missing' { Write-Host "  ${sp}: FALTA -> corre 'Publish-DartApi -PushShared' antes de -Apply" -ForegroundColor Red }
                            default   { Write-Host "  ${sp}: (estado desconocido)" -ForegroundColor Yellow }
                        }
                    }
                }

                # ─── Contrato de configuración (issue #79) y puerto (issue #83) ───
                if ($envEsSharedPlan) {
                    $ejemploPath = Join-Path $cwd '.env.example'
                    $clavesEjemplo = if (Test-Path -LiteralPath $ejemploPath) {
                        Get-DotEnvKeys -Lines @(Get-Content -LiteralPath $ejemploPath)
                    } else { $null }
                    $contrato = ConvertTo-EnvContractState -ExampleKeys $clavesEjemplo `
                                                           -ServerKeys (ConvertFrom-EnvKeysOutput -Lines $output)

                    Write-Host ""
                    Write-Host "  ─── Contrato de configuración (.env.example vs shared/.env) ───" -ForegroundColor Cyan
                    switch ($contrato.Level) {
                        'ok'   { Write-Host "  OK: $($contrato.Text)" -ForegroundColor Green }
                        'warn' { Write-Host "  AVISO: $($contrato.Text)" -ForegroundColor Yellow }
                        default {
                            Write-Host "  BLOQUEANTE: $($contrato.Text)" -ForegroundColor Red
                            Write-Host "  -Apply no procederá hasta que el servidor tenga esas claves." -ForegroundColor Red
                        }
                    }

                    $resPuerto = Resolve-NodeApiPort -LocalPort $puertoLocal `
                                                     -ServerPort "$((ConvertFrom-EnvValuesOutput -Lines $output)['PORT'])" `
                                                     -EnvFile $EnvFile
                    $port = $resPuerto.Port
                    if ($resPuerto.Level -eq 'ok') {
                        Write-Host "  Puerto:     $($resPuerto.Text)" -ForegroundColor Green
                    } else {
                        Write-Host "  BLOQUEANTE: $($resPuerto.Text)" -ForegroundColor Red
                    }
                }

                # ─── Retención de releases (ADR 0033) ──────
                $pruneSelection = $null
                if ($retention -ge 2) {
                    $pruneTarget = New-ApiPruneTarget -Cmdlet 'Publish-DartApi' -Name $appName -Entrypoint 'bin/server' `
                        -ProcessManager $processManager -UseSudo $cfg.UseSudo -Server $server -EnvFile $EnvFile -Ssh $sshConfig
                    $pruneSelection = Show-ReleasePrunePreview -Target $pruneTarget -Keep $retention -Release $release
                }

                # ─── 3. Acciones que realizará -Apply ──────
                $healthUrl = "http://127.0.0.1:$port$apiBasePath/health"
                $acciones = @()
                $acciones += "Compilar localmente: dart pub get + dart compile exe $($cfg.Entrypoint) (linux/x64, APP_VERSION=$($cfg.Version))"
                if ($envEsSharedPlan) {
                    $acciones += "Empaquetar bin/server en tar.gz y subirlo a ${ip}:/tmp/ (el .env NO se sube: se enlaza desde shared/)"
                } else {
                    $acciones += "Empaquetar bin/server + '$EnvFile' (como .env, sin MACSS_DEPLOY_*) en tar.gz y subirlo a ${ip}:/tmp/"
                }
                $acciones += "Instalar en ${remoteRoot}/${appName}/releases/${release}/ (bin/server ejecutable)"
                if (@($cfg.SharedPaths).Count -gt 0) {
                    $acciones += "Enlazar sharedPaths [$(@($cfg.SharedPaths) -join ', ')] desde shared/ (falla si no están staged)"
                }
                $acciones += "Actualizar symlink current -> $release"
                $acciones += "Configurar/reiniciar servicio ($processManager, sin intérprete, cwd = current)"
                $acciones += "Healthcheck en $healthUrl ($($cfg.HealthRetries) intentos cada $($cfg.HealthInterval)s)"
                if ($pruneSelection -and -not $pruneSelection.Blocked -and @($pruneSelection.Delete).Count -gt 0) {
                    $acciones += "Con el healthcheck OK, borrar $(@($pruneSelection.Delete).Count) release(s) viejo(s) (releases.keep: $retention)"
                }

                Write-Host ""
                Write-Host "  ─── Acciones que realizará -Apply ───" -ForegroundColor Cyan
                for ($i = 0; $i -lt $acciones.Count; $i++) {
                    Write-Host "  $($i + 1). $($acciones[$i])" -ForegroundColor White
                }
                Write-Host ""
            }

            # ═══════════════════════════════════════════════════
            # PUSH SHARED — subir/reemplazar (limpio) los sharedPaths en el servidor
            # ═══════════════════════════════════════════════════
            'PushShared' {
                $cwd = (Get-Location).Path
                Ensure-YamlModule

                $publishYamlPath = Join-Path $cwd 'publish.yaml'
                $pubspecPath = Join-Path $cwd 'pubspec.yaml'
                $envProdPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $cwd $EnvFile }

                if (-not (Test-Path $publishYamlPath)) { throw "No se encontró publish.yaml. Ejecute 'Publish-DartApi -Init' primero." }
                if (-not (Test-Path $pubspecPath)) { throw "No se encontró pubspec.yaml en $cwd." }
                if (-not (Test-Path $envProdPath)) { throw "No se encontró el env file '$EnvFile' en $cwd." }

                $deployConfig = (Get-Content $publishYamlPath -Raw) | ConvertFrom-Yaml
                $cfg = Resolve-DartApiConfig -PublishConfig $deployConfig -Pubspec (Read-DartPubspec -Path $pubspecPath)
                $appName = $cfg.Name

                $sharedList = @($cfg.SharedPaths)
                if ($sharedList.Count -eq 0) {
                    throw "publish.yaml no declara runtime.sharedPaths; no hay nada que subir."
                }

                $server = Resolve-DeployTargetFromEnv -ProjectRoot $cwd -EnvFile $EnvFile -Cmdlet 'Publish-DartApi'

                $sshConfig = Read-SSHConfig -HostAlias $server
                $user = $sshConfig.User
                $ip = $sshConfig.HostName
                $sshPort = $sshConfig.Port
                $privateKeyPath = $sshConfig.IdentityFile

                $remoteRoot = '/opt/app'
                $sharedDir = "$remoteRoot/$appName/shared"

                # ─── Validación local: cada sharedPath debe existir y no estar vacío ───
                # El origen del '.env' es el env file elegido (ADR 0004), no el '.env' local.
                foreach ($p in $sharedList) {
                    $localPath = Resolve-SharedSourcePath -SharedPath $p -ProjectRoot $cwd -EnvFile $EnvFile
                    if (-not (Test-Path $localPath)) {
                        throw "El sharedPath '$p' no existe localmente en $cwd. Nada que subir."
                    }
                    $nonEmpty = @(Get-ChildItem -LiteralPath $localPath -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 0 })
                    if ($nonEmpty.Count -eq 0) {
                        throw "El sharedPath '$p' está vacío localmente (sin archivos con contenido). No se sube."
                    }
                }
                # shared/.env lo carga bash en cada despliegue (issue #151): no subir uno que no carga.
                if ('.env' -in $sharedList) {
                    Assert-EnvFileBashSafe -EnvPath $envProdPath -EnvFile $EnvFile -Cmdlet 'Publish-DartApi -PushShared' `
                        -Refusal 'no sube el .env' -ProcessManager $cfg.ProcessManager `
                        -GeneratesEcosystem ([bool]($cfg.RuntimeEnv -or $cfg.Processes))
                }

                # ─── Probe remoto (read-only): crear vs reemplazar por path ───
                $probeLines = $sharedList | ForEach-Object { "if [ -e '$sharedDir/$_' ]; then echo 'EXISTS:$_'; else echo 'NEW:$_'; fi" }
                $probeScript = "#!/bin/bash`n" + ($probeLines -join "`n") + "`n"
                $tmpProbe = New-UnixTempFile -Content $probeScript -Prefix "psdevops_probe_shared_"
                try {
                    $remoteProbe = "/tmp/$([IO.Path]::GetFileName($tmpProbe))"
                    Invoke-RemoteCopy -LocalPath $tmpProbe -RemotePath $remoteProbe `
                                      -User $user -IP $ip -Port $sshPort -KeyPath $privateKeyPath `
                                      -Descripcion 'el sondeo de sharedPaths'
                    $probeOut = & ssh -i $privateKeyPath -p $sshPort "$($user)@$($ip)" "bash $remoteProbe; rm -f $remoteProbe" 2>&1
                } finally {
                    Remove-Item -LiteralPath $tmpProbe -ErrorAction SilentlyContinue
                }

                Write-Host "  Proyecto:   $appName" -ForegroundColor Cyan
                Write-Host "  Servidor:   $server ($ip)" -ForegroundColor Cyan
                Write-Host "  Shared dir: $sharedDir" -ForegroundColor Cyan
                Write-Host ""
                Write-Host "  ─── sharedPaths a subir (reemplazo limpio) ───" -ForegroundColor Cyan
                foreach ($line in $probeOut) {
                    if ($line -match '^EXISTS:(.+)$') { Write-Host "  $($Matches[1]): existe -> REEMPLAZO LIMPIO" -ForegroundColor Yellow }
                    elseif ($line -match '^NEW:(.+)$') { Write-Host "  $($Matches[1]): nuevo  -> CREAR" -ForegroundColor Green }
                }
                Write-Host ""

                if (-not (Confirm-MacssChange -Action "Push shared [$($sharedList -join ', ')] a '$server' ($ip), reemplazo limpio" -AutoApprove:$AutoApprove)) {
                    Write-Host "  PushShared cancelado." -ForegroundColor Yellow
                    return
                }

                # El '.env' que va al servidor no es un archivo del proyecto: sale del env file
                # elegido y sin las claves MACSS_DEPLOY_* (metadato de despliegue).
                $tarballName = "${appName}-shared.tar.gz"
                $localTarball = Join-Path ([System.IO.Path]::GetTempPath()) $tarballName
                $remoteTarball = "/tmp/$tarballName"
                Remove-Item -LiteralPath $localTarball -ErrorAction SilentlyContinue

                $staging = Join-Path ([System.IO.Path]::GetTempPath()) "psdevops_shared_$([guid]::NewGuid().ToString('N'))"
                New-Item -ItemType Directory -Path $staging -Force | Out-Null
                try {
                    foreach ($p in $sharedList) {
                        $origen = Resolve-SharedSourcePath -SharedPath $p -ProjectRoot $cwd -EnvFile $EnvFile
                        $destino = Join-Path $staging $p
                        New-Item -ItemType Directory -Path (Split-Path $destino -Parent) -Force | Out-Null
                        if ($p -eq '.env') {
                            $limpio = (Remove-DeployOnlyEnvKeys -Lines @(Get-Content -LiteralPath $origen)) -join "`n"
                            [IO.File]::WriteAllText($destino, $limpio + "`n", [Text.UTF8Encoding]::new($false))
                            Write-Host "  .env: desde '$EnvFile', sin MACSS_DEPLOY_*" -ForegroundColor DarkGray
                        } else {
                            Copy-Item -LiteralPath $origen -Destination $destino -Recurse -Force
                        }
                    }

                    $tarOut = & tar -czf $localTarball -C $staging @sharedList 2>&1
                } finally {
                    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
                }
                if (-not (Test-Path $localTarball)) { throw "Error al empaquetar los sharedPaths: $($tarOut -join ' ')" }

                try {
                    Write-Host "  Subiendo shared a $ip..." -ForegroundColor Cyan
                    Invoke-RemoteCopy -LocalPath $localTarball -RemotePath $remoteTarball `
                                      -User $user -IP $ip -Port $sshPort -KeyPath $privateKeyPath `
                                      -Descripcion 'el tarball de sharedPaths'

                    $pushScript = Get-BashScript -ScriptName "Push-Shared.sh" -Placeholders @{
                        '__NAME__'         = $appName
                        '__REMOTE_ROOT__'  = $remoteRoot
                        '__SHARED_PATHS__' = ($sharedList -join ' ')
                        '__USE_SUDO__'     = ($(if ($cfg.UseSudo) { '1' } else { '0' }))
                    }

                    $exitCode = Invoke-RemoteScript -ScriptContent $pushScript `
                                                    -User $user -IP $ip -Port $sshPort `
                                                    -KeyPath $privateKeyPath `
                                                    -ScriptPrefix "psdevops_push_shared_"
                    if ($exitCode -ne 0) { throw "Push-Shared.sh falló con código $exitCode." }

                    Write-Host ""
                    Write-Host "  Shared subido a $server ($ip): [$($sharedList -join ', ')]" -ForegroundColor Green
                    Write-Host ""

                    # Solo si se subió un .env (issue #84): el proceso lo lee una sola vez, al arrancar.
                    if ('.env' -in $sharedList) {
                        foreach ($linea in (New-SharedEnvRestartNotice -ProcessManager $cfg.ProcessManager `
                                                                       -AppName $appName -Server $server `
                                                                       -Cmdlet 'Publish-DartApi')) {
                            Write-Host "  $linea" -ForegroundColor Yellow
                        }
                        Write-Host ""
                    }
                } finally {
                    Remove-Item -LiteralPath $localTarball -ErrorAction SilentlyContinue
                }
            }
        }
    }
}
