<#
.SYNOPSIS
Compila y despliega una aplicación Flutter Web a un servidor Linux remoto vía SSH.

.DESCRIPTION
El cmdlet `Publish-FlutterWeb` gestiona el ciclo completo de despliegue de apps Flutter Web:
- Lee `name` y `version` de `pubspec.yaml` (single source of truth).
- Lee el puerto nginx de `publish.yaml`; el servidor destino sale del env file (ADR 0010).
- Compila con `Invoke-FlutterBuild -Web` y empaqueta los artefactos.
- Sube al servidor con releases versionados en /var/www/<name>/releases/ y symlink `current`.
- Configura nginx con un site dedicado en sites-available/ si no existe.

Se debe ejecutar desde la raíz del proyecto Flutter donde existen:
  - pubspec.yaml  (name, version)
  - publish.yaml  (puerto nginx — generar con -Init)
  - .env          (MACSS_DEPLOY_SSH_ALIAS — destino; gitignored)

.PARAMETER Init
Genera el archivo publish.yaml en el directorio actual.
Requiere que exista pubspec.yaml.

.PARAMETER Apply
Ejecuta el despliegue completo al servidor remoto. El destino sale de MACSS_DEPLOY_SSH_ALIAS
del env file elegido con -EnvFile; publish.yaml solo aporta el puerto nginx.

.PARAMETER Plan
Muestra las acciones que realizará -Apply sin ejecutarlas.
Consulta el servidor para mostrar: versión actual, si la release existe, estado de nginx.

.PARAMETER EnvFile
Env file que selecciona el entorno (default .env). Producción es explícita:
-EnvFile .env.production.

.PARAMETER Force
Despliega aunque el plan detecte problemas bloqueantes (ADR 0009). Sin este switch, -Apply
aborta antes de compilar cuando el plan ya sabe que el deploy fallará — p. ej. el puerto de
nginx está ocupado por otro proceso.

.EXAMPLE
Publish-FlutterWeb -Init

Genera publish.yaml en el directorio actual del proyecto Flutter.

.EXAMPLE
Publish-FlutterWeb -Plan

Muestra un reporte de lo que hará -Publish sin realizar cambios.

.EXAMPLE
Publish-FlutterWeb -Apply -EnvFile .env.production

Compila, empaqueta, sube y despliega la app al servidor nombrado por MACSS_DEPLOY_SSH_ALIAS
en .env.production.

.NOTES
Versión: 2.0.0
Autor: @ccisnedev
Requiere:
  - Flutter SDK instalado y en PATH
  - Configuración del host en ~/.ssh/config (Host, HostName, User, Port, IdentityFile)
  - nginx en el servidor remoto con sites-available/ y sites-enabled/
  - Módulo powershell-yaml para parseo de publish.yaml
#>
function Publish-FlutterWeb {

    [CmdletBinding(DefaultParameterSetName = 'Apply')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Init',
            HelpMessage = "Generate the configuration file (publish.yaml)")]
        [switch]$Init,

        [Parameter(Mandatory, ParameterSetName = 'Plan',
            HelpMessage = "Dry-run: show what -Apply would do, without making changes")]
        [switch]$Plan,

        [Parameter(Mandatory, ParameterSetName = 'Apply',
            HelpMessage = "Execute the deployment to the remote server")]
        [switch]$Apply,

        [Parameter(ParameterSetName = 'Apply',
            HelpMessage = "Skip the confirmation prompt for unattended/CI use (ADR 0002)")]
        [switch]$AutoApprove,

        [Parameter(ParameterSetName = 'Apply',
            HelpMessage = "Deploy even if the plan reports blocking problems (ADR 0009)")]
        [switch]$Force,

        [Parameter(ParameterSetName = 'Apply',
            HelpMessage = "Env file selecting the environment (default .env). Its MACSS_DEPLOY_SSH_ALIAS names the target; prod is explicit: -EnvFile .env.production")]
        [Parameter(ParameterSetName = 'Plan',
            HelpMessage = "Env file selecting the environment (default .env). Its MACSS_DEPLOY_SSH_ALIAS names the target.")]
        [string]$EnvFile = '.env'
    )

    begin {
        $ErrorActionPreference = 'Stop'
        Ensure-YamlModule
    }

    process {
        # Banner
        Show-MacssBanner -Title 'Publish-FlutterWeb'

        # Deprecation notice for the pre-ADR-0002 vocabulary.
        if ($MyInvocation.Line -match '-(Publish|DeployReport)\b') {
        }

        switch ($PSCmdlet.ParameterSetName) {

            # ═══════════════════════════════════════════════════
            # INIT — Generar publish.yaml
            # ═══════════════════════════════════════════════════
            'Init' {
                $cwd = (Get-Location).Path

                # Validar pubspec.yaml (es un proyecto Flutter)
                $pubspecPath = Join-Path $cwd "pubspec.yaml"
                if (-not (Test-Path $pubspecPath)) {
                    throw "No se encontró pubspec.yaml en $cwd. Ejecute este cmdlet dentro de un proyecto Flutter."
                }

                # Validar que publish.yaml no exista (ni el legacy deploy.yaml)
                $publishYamlPath = Join-Path $cwd "publish.yaml"
                if (Test-Path $publishYamlPath) {
                    throw "Ya existe publish.yaml en $cwd. Elimínelo primero si desea regenerar la configuración."
                }
                if (Test-Path (Join-Path $cwd "deploy.yaml")) {
                    throw "Existe deploy.yaml (nombre anterior) en $cwd. Renómbrelo a publish.yaml o elimínelo antes de regenerar."
                }

                # Leer pubspec.yaml para mostrar información
                $pubspec = Get-Content $pubspecPath -Raw | ConvertFrom-Yaml
                $appName = $pubspec.name
                $appVersion = ($pubspec.version -split '\+')[0]

                Write-Host "  Proyecto:  $appName" -ForegroundColor Cyan
                Write-Host "  Versión:   $appVersion" -ForegroundColor Cyan
                Write-Host ""

                # Copiar template publish.yaml
                $templatePath = Join-Path $PSScriptRoot "..\Resources\Publish-FlutterWeb\templates\publish.yaml"
                if (-not (Test-Path $templatePath)) {
                    throw "Template no encontrado: $templatePath"
                }
                Copy-Item -Path $templatePath -Destination $publishYamlPath
                Write-Host "  Creado: publish.yaml" -ForegroundColor Green

                # Env files (ADR 0007 §4, ADR 0010 §7): el destino vive aqui, no en publish.yaml.
                # Un proyecto Flutter no suele tener .env, asi que es una convencion nueva en el
                # repo y su unico proposito es nombrar el destino del despliegue.
                . "$PSScriptRoot/../Private/PublishHelpers.ps1"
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

                # Gitignorar los env files. Sembrar el destino sin ignorarlo dejaria el alias camino
                # de quedar versionado, que es justo lo que ADR 0010 vino a evitar.
                $gitignorePath = Join-Path $cwd ".gitignore"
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

                # Instrucciones
                Write-Host ""
                Write-Host "  Configuración creada. Próximos pasos:" -ForegroundColor Green
                Write-Host "    1. Edite .env → MACSS_DEPLOY_SSH_ALIAS=<su alias de ~/.ssh/config>" -ForegroundColor DarkGray
                Write-Host "    2. Edite publish.yaml → cambie 'port' por el puerto nginx deseado" -ForegroundColor DarkGray
                Write-Host "    3. Deploy: Publish-FlutterWeb -Apply           (usa .env)" -ForegroundColor DarkGray
                Write-Host "              Publish-FlutterWeb -Apply -EnvFile .env.production   (prod, explícito)" -ForegroundColor DarkGray
                Write-Host ""
            }

            # ═══════════════════════════════════════════════════
            # PUBLISH — Despliegue completo
            # ═══════════════════════════════════════════════════
            'Apply' {
                $cwd = (Get-Location).Path

                # ─── 1. Cargar helpers ───────────────────────
                . "$PSScriptRoot/../Private/PublishHelpers.ps1"
                . "$PSScriptRoot/../Private/Read-SSHConfig.ps1"
                . "$PSScriptRoot/../Private/DeployPlan.ps1"
                . "$PSScriptRoot/../Private/FlutterWebPlan.ps1"
                . "$PSScriptRoot/../Private/FlutterBuildEnv.ps1"

                # ─── 0. Validaciones ─────────────────────────
                $pubspecPath = Join-Path $cwd "pubspec.yaml"
                $configResolution = Resolve-PublishConfigPath -ProjectRoot $cwd
                $publishYamlPath = $configResolution.Path

                if (-not (Test-Path $pubspecPath)) {
                    throw "No se encontró pubspec.yaml en $cwd. Ejecute este cmdlet dentro de un proyecto Flutter."
                }
                if (-not $publishYamlPath) {
                    throw "No se encontró publish.yaml. Ejecute 'Publish-FlutterWeb -Init' primero."
                }
                if ($configResolution.IsLegacy) {
                    Deny-DeprecatedUsage -Cmdlet 'Publish-FlutterWeb' -What 'deploy.yaml' `
                        -UseInstead 'publish.yaml' -Since '6.0.0' `
                        -Detail "Renombre el archivo: el contenido no cambia." -Reference 'ADR 0012'
                }

                # ─── 2. Leer configuración ───────────────────
                # pubspec.yaml (name, version)
                $pubspec = Get-Content $pubspecPath -Raw | ConvertFrom-Yaml
                $appName = $pubspec.name
                $appVersion = ($pubspec.version -split '\+')[0]  # sin build metadata
                $release = "v$appVersion"

                # publish.yaml (port). El destino NO sale de aqui: un alias SSH es machine-local
                # y versionarlo obliga a editar un archivo del repo para cambiar de entorno.
                $deployConfig = Get-Content $publishYamlPath -Raw | ConvertFrom-Yaml
                $port = $deployConfig.port

                # El destino sale del env file elegido con -EnvFile (ADR 0010). Un 'server:'
                # sobreviviente en publish.yaml hace fallar con la instruccion de migrarlo.
                $server = Resolve-DeployTargetFromEnv -ProjectRoot $cwd -EnvFile $EnvFile `
                              -LegacyServer $deployConfig.server -Cmdlet 'Publish-FlutterWeb'

                # El mismo env file da los dart-defines del build (ADR 0018). Si no existe (un
                # runner que exporta MACSS_DEPLOY_SSH_ALIAS al proceso), se compila sin defines,
                # salvo que la app declare variables en .env.example: entonces el plan bloquea
                # (ADR 0018 §8), porque compilaria con URLs vacias y el deploy saldria en verde.
                $buildEnvPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $cwd $EnvFile }
                $buildEnv = if (Test-Path -LiteralPath $buildEnvPath -PathType Leaf) {
                    Get-FlutterBuildEnv -Path $buildEnvPath
                } else { $null }
                $contractProblems = @(Test-FlutterEnvContract -ProjectRoot $cwd -BuildEnv $buildEnv)

                # ─── 3. Validaciones de config ───────────────
                if (-not $port) {
                    throw "No se encontró 'port:' en publish.yaml."
                }
                # El template siembra un placeholder a proposito: un numero por defecto se queda
                # tal cual y acaba desplegando contra un puerto que nadie sirve.
                $portNum = 0
                if (-not [int]::TryParse([string]$port, [ref]$portNum) -or $portNum -lt 1 -or $portNum -gt 65535) {
                    throw "publish.yaml declara 'port: $port', que no es un puerto valido. " +
                          "Ponga el puerto en el que nginx sirve esta app (1-65535)."
                }
                $port = $portNum

                # ─── 4. SSH Config ───────────────────────────
                $sshConfig = Read-SSHConfig -HostAlias $server
                $user = $sshConfig.User
                $ip = $sshConfig.HostName
                $sshPort = $sshConfig.Port
                $privateKeyPath = $sshConfig.IdentityFile

                # ─── Constantes remotas ──────────────────────
                $remoteWebRoot = "/var/www"

                # ─── Plan (ADR 0009): -Apply renders the SAME plan as -Plan before confirming
                #     (ADR 0002 §"Confirmation flow" step 1). No report file is written on -Apply.
                #     NB: the local is $deployPlan, not $plan — $plan would alias the [switch]$Plan
                #     parameter (variables are case-insensitive) and fail the type coercion. ───
                $deployPlan = Get-FlutterWebPlan -AppName $appName -Release $release `
                    -Server $server -User $user -IP $ip -SshPort $sshPort `
                    -PrivateKeyPath $privateKeyPath -Port $port -RemoteWebRoot $remoteWebRoot `
                    -BuildEnv $buildEnv -ContractProblems $contractProblems
                Show-DeployPlan -Plan $deployPlan

                # ─── Blockers (ADR 0009) ─────────────────────
                #     The plan already knows this apply will fail (e.g. the nginx port is taken).
                #     Stop before building and uploading toward a late failure — under
                #     -AutoApprove nobody is reading the red row. -Force overrides.
                $blockers = @(Get-DeployPlanBlocker -Plan $deployPlan)
                if ($blockers.Count -gt 0) {
                    if (-not $Force) {
                        throw ("El plan reporta $($blockers.Count) problema(s) que harán fallar el deploy:`n" +
                            "  - " + ($blockers -join "`n  - ") + "`n" +
                            "Corrija el problema o repita con -Force para desplegar de todos modos.")
                    }
                    Write-Warning "Continuando pese a $($blockers.Count) problema(s) del plan (-Force)."
                }

                # ─── Confirmation (ADR 0002) ─────────────────
                if (-not (Confirm-MacssChange -Action "Deploy $appName $release to '$server' (port $port)" -AutoApprove:$AutoApprove)) {
                    Write-Host "  Apply cancelled." -ForegroundColor Yellow
                    return
                }

                $zipFileName = "${appName}_web_${release}.zip"
                $remoteZipPath = "/tmp/$zipFileName"

                # ─── 5. Build Flutter Web ────────────────────
                $webBuildFolder = "release/app_${appName}_v${appVersion}_web"
                if (Test-Path $webBuildFolder) {
                    Write-Host "  Limpiando build anterior: $webBuildFolder" -ForegroundColor Yellow
                    Remove-Item -Recurse -Force $webBuildFolder
                }

                Write-Host "  Compilando Flutter Web..." -ForegroundColor Cyan
                if ($buildEnv) {
                    Invoke-FlutterBuild -Web -EnvFile $buildEnv.Path
                } else {
                    Invoke-FlutterBuild -Web
                }
                $webBuildPath = Join-Path $cwd $webBuildFolder

                if (-not (Test-Path (Join-Path $webBuildPath "index.html"))) {
                    throw "Build Flutter Web no generó index.html. Verifique que 'flutter build web' funciona correctamente."
                }
                Write-Host "  Build completado: $webBuildFolder" -ForegroundColor Green

                # ─── 6. Comprimir artefactos ─────────────────
                Write-Host "  Comprimiendo artefactos..." -ForegroundColor Cyan
                $localZipPath = Join-Path ([System.IO.Path]::GetTempPath()) $zipFileName

                if (Test-Path $localZipPath) {
                    Remove-Item $localZipPath -Force
                }
                Compress-Archive -Path "$webBuildPath\*" -DestinationPath $localZipPath -CompressionLevel Optimal -Force

                $zipSize = [math]::Round((Get-Item $localZipPath).Length / 1MB, 1)
                Write-Host "  Zip: $zipFileName ($($zipSize) MB)" -ForegroundColor Green

                try {
                    # ─── 7. SCP: subir zip ───────────────────
                    Write-Host "  Subiendo archivos a $ip..." -ForegroundColor Cyan
                    Invoke-RemoteCopy -LocalPath $localZipPath -RemotePath $remoteZipPath `
                                      -User $user -IP $ip -Port $sshPort -KeyPath $privateKeyPath `
                                      -Descripcion 'el zip del release'
                    Write-Host "    Zip subido" -ForegroundColor Green

                    # ─── 8. Instalar release ─────────────────
                    Write-Host "  Instalando release $release..." -ForegroundColor Cyan

                    $installScript = Get-BashScript -ScriptName "Install-FlutterWeb.sh" -Placeholders @{
                        '__NAME__'     = $appName
                        '__VERSION__'  = $appVersion
                        '__WEB_ROOT__' = $remoteWebRoot
                    }

                    $exitCode = Invoke-RemoteScript -ScriptContent $installScript `
                                                    -User $user -IP $ip -Port $sshPort `
                                                    -KeyPath $privateKeyPath `
                                                    -ScriptPrefix "psdevops_install_flutterweb_"

                    if ($exitCode -ne 0) {
                        throw "Instalación falló con código $exitCode. Revise la salida anterior."
                    }

                    # ─── 9. Configurar nginx ─────────────────
                    Write-Host "  Verificando configuración nginx..." -ForegroundColor Cyan

                    $nginxScript = Get-BashScript -ScriptName "Configure-NginxSite.sh" -Placeholders @{
                        '__NAME__' = $appName
                        '__PORT__' = $port.ToString()
                    }

                    $exitCode = Invoke-RemoteScript -ScriptContent $nginxScript `
                                                    -User $user -IP $ip -Port $sshPort `
                                                    -KeyPath $privateKeyPath `
                                                    -ScriptPrefix "psdevops_nginx_flutterweb_"

                    if ($exitCode -ne 0) {
                        throw "Configuración de nginx falló con código $exitCode"
                    }

                    # ─── 10. Verificación ────────────────────
                    # No basta con que algo responda en el puerto: se comprueba que se esté
                    # sirviendo LA VERSIÓN QUE SE ACABA DE DESPLEGAR (WebVerification.ps1).
                    #
                    # Un desajuste es un fallo del despliegue, no un aviso. El caso de
                    # 'agenda' —servía desde un directorio plano, así que mover 'current' no
                    # cambiaba nada de cara al usuario— terminaba en verde con el check
                    # anterior, que solo miraba el código HTTP del puerto declarado.
                    Write-Host "  Verificando lo que se sirve..." -ForegroundColor Cyan

                    $verificacion = Invoke-WebVerification -Port $port -ExpectedVersion $appVersion `
                                                           -User $user -IP $ip -SshPort $sshPort `
                                                           -KeyPath $privateKeyPath

                    switch ($verificacion.Level) {
                        'ok'   { Write-Host "  OK: $($verificacion.Text)" -ForegroundColor Green }
                        'warn' { Write-Host "  AVISO: $($verificacion.Text)" -ForegroundColor Yellow }
                        default {
                            Write-Host "  FALLO: $($verificacion.Text)" -ForegroundColor Red
                            throw ("El release se subió pero la verificación falló: " +
                                   "$($verificacion.Text). Los archivos están en el servidor; " +
                                   "revise el 'root' del site de nginx y el symlink 'current'.")
                        }
                    }

                    # ─── Éxito ───────────────────────────────
                    Write-Host ""
                    Write-Host "══════════════════════════════════════════════════" -ForegroundColor Green
                    Write-Host "  Deploy completado: $appName $release" -ForegroundColor Green
                    Write-Host "══════════════════════════════════════════════════" -ForegroundColor Green
                    Write-Host "  Servidor:  $ip" -ForegroundColor White
                    Write-Host "  Release:   $remoteWebRoot/$appName/releases/$release" -ForegroundColor White
                    Write-Host "  Nginx:     puerto $port" -ForegroundColor White
                    Write-Host "══════════════════════════════════════════════════" -ForegroundColor Green
                    Write-Host ""

                } finally {
                    # Limpiar archivos temporales locales
                    Remove-Item -LiteralPath $localZipPath -ErrorAction SilentlyContinue
                }
            }

            # ═══════════════════════════════════════════════════
            # DEPLOY REPORT — Reporte pre-deploy (dry-run)
            # ═══════════════════════════════════════════════════
            'Plan' {
                $cwd = (Get-Location).Path

                # ─── 1. Cargar helpers ───────────────────────
                . "$PSScriptRoot/../Private/PublishHelpers.ps1"
                . "$PSScriptRoot/../Private/Read-SSHConfig.ps1"
                . "$PSScriptRoot/../Private/DeployPlan.ps1"
                . "$PSScriptRoot/../Private/FlutterWebPlan.ps1"
                . "$PSScriptRoot/../Private/FlutterBuildEnv.ps1"

                # ─── 0. Validaciones ─────────────────────────
                $pubspecPath = Join-Path $cwd "pubspec.yaml"
                $configResolution = Resolve-PublishConfigPath -ProjectRoot $cwd
                $publishYamlPath = $configResolution.Path

                if (-not (Test-Path $pubspecPath)) {
                    throw "No se encontró pubspec.yaml en $cwd. Ejecute este cmdlet dentro de un proyecto Flutter."
                }
                if (-not $publishYamlPath) {
                    throw "No se encontró publish.yaml. Ejecute 'Publish-FlutterWeb -Init' primero."
                }
                if ($configResolution.IsLegacy) {
                    Deny-DeprecatedUsage -Cmdlet 'Publish-FlutterWeb' -What 'deploy.yaml' `
                        -UseInstead 'publish.yaml' -Since '6.0.0' `
                        -Detail "Renombre el archivo: el contenido no cambia." -Reference 'ADR 0012'
                }

                # ─── 2. Leer configuración ───────────────────
                $pubspec = Get-Content $pubspecPath -Raw | ConvertFrom-Yaml
                $appName = $pubspec.name
                $appVersion = ($pubspec.version -split '\+')[0]
                $release = "v$appVersion"

                # publish.yaml (port). El destino NO sale de aqui: un alias SSH es machine-local
                # y versionarlo obliga a editar un archivo del repo para cambiar de entorno.
                $deployConfig = Get-Content $publishYamlPath -Raw | ConvertFrom-Yaml
                $port = $deployConfig.port

                # El destino sale del env file elegido con -EnvFile (ADR 0010). Un 'server:'
                # sobreviviente en publish.yaml hace fallar con la instruccion de migrarlo.
                $server = Resolve-DeployTargetFromEnv -ProjectRoot $cwd -EnvFile $EnvFile `
                              -LegacyServer $deployConfig.server -Cmdlet 'Publish-FlutterWeb'

                # El mismo env file da los dart-defines del build (ADR 0018). Si no existe (un
                # runner que exporta MACSS_DEPLOY_SSH_ALIAS al proceso), se compila sin defines,
                # salvo que la app declare variables en .env.example: entonces el plan bloquea
                # (ADR 0018 §8), porque compilaria con URLs vacias y el deploy saldria en verde.
                $buildEnvPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $cwd $EnvFile }
                $buildEnv = if (Test-Path -LiteralPath $buildEnvPath -PathType Leaf) {
                    Get-FlutterBuildEnv -Path $buildEnvPath
                } else { $null }
                $contractProblems = @(Test-FlutterEnvContract -ProjectRoot $cwd -BuildEnv $buildEnv)

                # ─── 3. Validaciones de config ───────────────
                if (-not $port) {
                    throw "No se encontró 'port:' en publish.yaml."
                }
                # El template siembra un placeholder a proposito: un numero por defecto se queda
                # tal cual y acaba desplegando contra un puerto que nadie sirve.
                $portNum = 0
                if (-not [int]::TryParse([string]$port, [ref]$portNum) -or $portNum -lt 1 -or $portNum -gt 65535) {
                    throw "publish.yaml declara 'port: $port', que no es un puerto valido. " +
                          "Ponga el puerto en el que nginx sirve esta app (1-65535)."
                }
                $port = $portNum

                # ─── 4. SSH Config ───────────────────────────
                $sshConfig = Read-SSHConfig -HostAlias $server
                $user = $sshConfig.User
                $ip = $sshConfig.HostName
                $sshPort = $sshConfig.Port
                $privateKeyPath = $sshConfig.IdentityFile

                $remoteWebRoot = "/var/www"

                Write-Host "  Modo: SOLO REPORTE (no se realizarán cambios)" -ForegroundColor Yellow

                # ─── 5. Construir y mostrar el plan (compartido con -Apply, ADR 0009) ───
                #     NB: el local es $deployPlan, no $plan — $plan aliasea el parámetro
                #     [switch]$Plan (variables case-insensitive) y rompe la coerción de tipo.
                $deployPlan = Get-FlutterWebPlan -AppName $appName -Release $release `
                    -Server $server -User $user -IP $ip -SshPort $sshPort `
                    -PrivateKeyPath $privateKeyPath -Port $port -RemoteWebRoot $remoteWebRoot `
                    -BuildEnv $buildEnv -ContractProblems $contractProblems
                Show-DeployPlan -Plan $deployPlan

                # ─── 6. Persistir el reporte de cambios (ADR 0009) — solo en -Plan ───
                $reportPath = Save-DeployPlan -Plan $deployPlan -ProjectRoot $cwd
                Write-Host "  Reporte del plan: $reportPath" -ForegroundColor DarkGray
                Write-Host ""
            }
        }
    }
}
