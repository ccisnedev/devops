<#
.SYNOPSIS
Despliega una API Node.js/TypeScript a un servidor Linux remoto vía SSH.

.DESCRIPTION
El cmdlet `Publish-NodeApi` gestiona el ciclo completo de despliegue de APIs TypeScript:
- Lee `name` y `version` de `package.json` (single source of truth).
- Lee la configuración de despliegue de `publish.yaml`.
- Arma el artefacto desde el commit HEAD, nunca en la carpeta del proyecto (ADR 0031): hace un
  clon superficial de git del commit, con su .git (un build que llama a git funciona, issue #221),
  en un directorio temporal de Linux -en Windows, dentro de WSL, en su sistema de archivos y no en
  /mnt/c- y ahí, en la carpeta del componente, corre npm ci + npm run build + npm ci --omit=dev
  (build:true) o npm ci --omit=dev (build:false). El node_modules, el dist y los archivos
  generados de la carpeta del proyecto no se tocan, y los módulos nativos (*.node) salen
  compilados para Linux. Antes de subir verifica que exista el entrypoint. Solo lo versionado
  llega al build: un .npmrc gitignoreado no se usa (el plan avisa; el ~/.npmrc de WSL sí).
  macOS no sirve para armar.
- El gestor de paquetes lo decide el campo packageManager del package.json más cercano que lo
  tenga, desde la carpeta del componente hasta la raíz del repositorio (ADR 0034); no hay clave
  en publish.yaml. Sin el campo, o con npm@..., npm como arriba. Con pnpm@X.Y.Z (pnpm 10 o
  posterior, versión exacta): usa el repositorio entero en HEAD (la raíz del workspace, con
  el lockfile, pnpm-workspace.yaml y los parches, puede estar arriba del componente), instala esa
  versión con npm install --prefix <tmp>/pm, y en la carpeta del componente corre
  pnpm install --frozen-lockfile (los dos modos), pnpm run build (build:true) y
  pnpm --filter . deploy --prod --config.force-legacy-deploy=false <tmp>/prod. El paquete lleva
  la salida del build, package.json y el ecosystem de la carpeta del componente, y node_modules
  de la carpeta de deploy. Si el lockfile o un parche no coinciden, falla el install congelado y
  se muestra el mensaje de pnpm. Cualquier otro valor (yarn@..., bun@..., pnpm@9..., un rango, un
  tag, un sufijo +sha) es un bloqueante de -Plan y -Apply se niega antes de compilar, conectarse
  o subir nada. Límites: lo que el build escriba dentro de node_modules no viaja (genérelo en la
  salida del build); pnpm deploy necesita un workspace (un proyecto de un paquete agrega un
  pnpm-workspace.yaml) y, de pnpm 10.0 a 12.1, injectWorkspacePackages: true; los paquetes
  internos viajan como los publicaría pnpm pack; un addon nativo tiene que venir de un registro
  (pnpm deploy no corre los scripts de instalación de un paquete del workspace ni de un file:).
- El major de Node del entorno de build (WSL) tiene que ser el del servidor (fila Node del plan
  y del resumen): si difieren, o si no se puede leer alguno de los dos, -Plan lo marca como
  bloqueante y -Apply se niega antes de compilar. No hay opt-out. En el servidor, node se busca
  como al arrancar la app (nvm si existe, luego el PATH). Que la app cargue sus módulos nativos,
  o que pm2 la arranque con otro node ('interpreter', el daemon en modo cluster), lo tiene que
  detectar su /health (ADR 0031).
- Sube dist/ + node_modules/ + package.json al servidor (no requiere internet en el servidor).
- Usa releases versionados con symlink `current`, movido en un solo paso.
- Soporta systemd (default) y PM2 como process managers.
- Con pm2, cada app del ecosystem tiene que declarar un cwd dentro de `current` (#148, ADR 0005
  §4): sin él pm2 la ancla al release físico y un restart o un rollback siguen corriendo el
  código viejo. El ecosystem.config.json que genera el módulo (runtime.env / runtime.processes)
  ya lo declara. Uno escrito a mano en .json se revisa en -Plan y antes de confirmar; un .js o
  .cjs es código y lo evalúa el servidor antes de mover `current`. Si falta, no se despliega.
- Verifica con un healthcheck en {basePath}/health: health.retries intentos, cada
  health.interval segundos. Cada intento va directo a 127.0.0.1 (sin proxy), tiene un tope de
  10 s (5 s para conectar) y pasa solo con una respuesta 2xx completa (no sigue redirecciones);
  un intento cortado o con otro código se reintenta, y la salida dice el motivo. Con
  health.releaseField en publish.yaml (el nombre de un campo del JSON, por ejemplo `release`),
  la respuesta tiene que decir el release recién instalado; la app lo lee del archivo RELEASE
  junto a su propio código, nunca del directorio de trabajo ni del entorno. Sin la clave, el
  plan y el resumen lo avisan.
- -ShowReleases lista los releases del servidor y marca `current` y `previous`; -RollbackTo
  vuelve a uno de ellos sin compilar ni subir nada (ADR 0026, ADR 0027). Cada despliegue y cada
  rollback quedan en /opt/app/<name>/.macss/history.
- Con `releases.keep: N` en publish.yaml, después de un despliegue con healthcheck OK se borran
  los releases más viejos hasta que queden N (ADR 0033). -PruneReleases hace lo mismo sin
  desplegar.

Se debe ejecutar desde la raíz del proyecto donde existen:
  - package.json   (name, version)
  - tsconfig.json  (proyecto TypeScript)
  - publish.yaml   (servidor, runtime, health, api — generar con -Init)
  - .env.production (variables de entorno — se copia al servidor como .env, salvo que
                     '.env' se declare en runtime.sharedPaths: entonces la configuración vive
                     en el servidor y el release la enlaza). Con pm2 sin ecosystem el servidor
                     lo carga con bash: un valor con espacios o caracteres de shell va entre
                     comillas simples (CLAVE='valor con espacios'). -Plan lo marca como
                     bloqueante y -Apply y -PushShared no suben nada; los mensajes dicen línea
                     y clave, nunca el valor.

.PARAMETER Init
Genera los archivos de configuración (publish.yaml y .env.production) en el directorio actual.
Requiere que existan package.json y tsconfig.json.

.PARAMETER Publish
Ejecuta el despliegue completo al servidor remoto.
El destino sale del env file elegido (MACSS_DEPLOY_SSH_ALIAS, ADR 0004); publish.yaml aporta
la configuración de runtime.
Sube el env file como .env del release, salvo que '.env' esté declarado en
runtime.sharedPaths: en ese caso la configuración vive en shared/ y solo se enlaza, y antes de
desplegar se comprueba que el servidor tenga las claves que .env.example declara.

.PARAMETER DeployReport
Muestra las acciones que realizará -Publish sin ejecutarlas.
Consulta el servidor para mostrar: versión actual, si la release existe, estado del servicio.
Dice también desde qué commit, qué árbol, con qué gestor de paquetes (y su versión y el archivo
que lo declara) y dónde se arma el artefacto (fila Origen), y la versión de Node
del build y del servidor (fila Node): si los majors difieren, es un bloqueante.

.PARAMETER AllowDirty
Con cambios sin commitear en lo que se archiva, -Apply se niega: el artefacto se arma desde HEAD
y esos cambios no irían en el release. Con npm es la carpeta del componente; con pnpm, el
repositorio entero (un lockfile o un parche sin commitear tampoco irían). -AllowDirty despliega
HEAD igual, sin esos cambios, y marca el release -dirty. Vale para build:true y build:false.

.PARAMETER ShowReleases
Lista los releases del servidor (fecha, tamaño, si están completos), marca `current` y
`previous`, y muestra cómo volver a uno. Solo lee: no compila ni mira el árbol git.

.PARAMETER RollbackTo
Release al que volver: `previous` o el nombre exacto que da -ShowReleases. Sin -Apply solo muestra
el plan: qué vuelve (el código, su .env y su ecosystem.config.json), las claves del .env que
cambian (solo nombres), el puerto, y lo que no vuelve (la base de datos, shared/ y la versión de
Node del servidor). Con -Apply mueve `current`, reinicia como el despliegue, hace el healthcheck
en el puerto del destino y busca las fallas operativas: un proceso que no se reinició o corre
desde otro release (su directorio o su script), un arranque con código en línea (--eval y
parecidos) y otro proceso en el puerto; si algo falla, vuelve al release en que estaba.
Con health.releaseField en publish.yaml, el healthcheck tiene que responder el release destino:
es lo que prueba que la respuesta del healthcheck la generó el código del destino (ADR 0027 §6).
Sin él, el plan avisa que la verificación no lo prueba. Con la clave, un release desplegado
antes de que la app expusiera el campo no sirve de destino: responde sin él, el rollback falla
por identidad y vuelve. Para volver a uno de esos, quite health.releaseField de publish.yaml
para ese rollback y acepte el aviso de la fila Identidad.

.PARAMETER PruneReleases
Borra los releases viejos sin desplegar, con las reglas de releases.keep (ADR 0033): nunca
current, previous ni uno que use un proceso (su directorio, un archivo abierto, pm2 aunque esté
detenido, la unidad de systemd). Sin -Apply solo muestra qué borraría y cuánto libera. No
compila, no sube nada, no mira el árbol git ni reinicia procesos.

.PARAMETER Keep
Con -PruneReleases: cuántos releases conservar (mínimo 2), en lugar del releases.keep de
publish.yaml.

.EXAMPLE
Publish-NodeApi -Init

Genera publish.yaml y .env.production en el directorio actual del proyecto TypeScript.

.EXAMPLE
Publish-NodeApi -DeployReport

Muestra un reporte de lo que hará -Publish sin realizar cambios.

.EXAMPLE
Publish-NodeApi -Publish

Empaqueta, sube y despliega la API al servidor configurado en publish.yaml. Acepta el nombre anterior deploy.yaml con aviso de deprecación.

.EXAMPLE
Publish-NodeApi -EnvFile .env.production -ShowReleases

.EXAMPLE
Publish-NodeApi -EnvFile .env.production -RollbackTo previous -Plan

.EXAMPLE
Publish-NodeApi -EnvFile .env.production -RollbackTo v1.2.3+abc1234 -Apply

.EXAMPLE
Publish-NodeApi -EnvFile .env.production -PruneReleases

Muestra qué releases borraría la retención y cuánto espacio libera; con -Apply los borra.

.NOTES
Versión: 2.0.0
Autor: @ccisnedev
Requiere:
  - Configuración del host en ~/.ssh/config (Host, HostName, User, Port, IdentityFile)
  - Un repositorio git: el artefacto se arma desde HEAD, con el lockfile versionado
  - Node.js y npm en Linux para el build: en Windows, dentro de WSL; en Linux, los del equipo.
    Con pnpm, npm instala la versión declarada en el temporal del build (sin Corepack)
  - Node.js en el servidor remoto (solo runtime, no necesita internet), del mismo major que el
    del build
  - PM2 o systemd según la configuración de publish.yaml
  - Módulo powershell-yaml para parseo de publish.yaml
#>
function Publish-NodeApi {

    [CmdletBinding(DefaultParameterSetName = 'Apply')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Init',
            HelpMessage = "Generate configuration files (publish.yaml and .env.production)")]
        [switch]$Init,

        [Parameter(Mandatory, ParameterSetName = 'Plan',
            HelpMessage = "Dry-run: show what -Apply would do, without making changes")]
        [Parameter(ParameterSetName = 'RollbackPlan',
            HelpMessage = "Show the rollback plan without making changes (the default for -RollbackTo)")]
        [Parameter(ParameterSetName = 'PrunePlan',
            HelpMessage = "Show which releases would be deleted, without deleting (the default for -PruneReleases)")]
        [switch]$Plan,

        [Parameter(Mandatory, ParameterSetName = 'Apply',
            HelpMessage = "Execute the deployment to the remote server")]
        [Parameter(Mandatory, ParameterSetName = 'RollbackApply',
            HelpMessage = "Move 'current' to the release, restart, verify it and revert if it fails")]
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
        [Parameter(ParameterSetName = 'PushShared',
            HelpMessage = "Skip the confirmation prompt for unattended/CI use (ADR 0002)")]
        [Parameter(ParameterSetName = 'RollbackApply',
            HelpMessage = "Skip the confirmation prompt for unattended/CI use (ADR 0002)")]
        [Parameter(ParameterSetName = 'PruneApply',
            HelpMessage = "Skip the confirmation prompt for unattended/CI use (ADR 0002)")]
        [switch]$AutoApprove,

        [Parameter(ParameterSetName = 'Apply',
            HelpMessage = "Deploy HEAD even with uncommitted changes (they are not included; the release is tagged -dirty)")]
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
        [Parameter(ParameterSetName = 'ShowReleases',
            HelpMessage = "Env file selecting the environment (default .env). Its MACSS_DEPLOY_SSH_ALIAS names the target.")]
        [Parameter(ParameterSetName = 'RollbackPlan',
            HelpMessage = "Env file selecting the environment (default .env). Its MACSS_DEPLOY_SSH_ALIAS names the target.")]
        [Parameter(ParameterSetName = 'RollbackApply',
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
        # Banner
        Show-MacssBanner -Title 'Publish-NodeApi'

        # Deprecation notice for the pre-ADR-0002 vocabulary.
        if ($MyInvocation.Line -match '-(Publish|DeployReport)\b') {
        }

        # ─── -ShowReleases y -RollbackTo (ADR 0026, ADR 0027): no compilan ni miran el árbol git ─
        if ($PSCmdlet.ParameterSetName -in 'ShowReleases', 'RollbackPlan', 'RollbackApply') {
            Ensure-YamlModule
            return Invoke-NodeApiReleaseCommand -Mode $PSCmdlet.ParameterSetName -ProjectRoot (Get-Location).Path `
                -EnvFile $EnvFile -RollbackTo $RollbackTo -AutoApprove:$AutoApprove `
                -Keep $(if ($PSCmdlet.ParameterSetName -eq 'ShowReleases') { Get-PublishRetention -ProjectRoot (Get-Location).Path } else { 0 })
        }

        # ─── -PruneReleases (ADR 0033): solo borra releases viejos ─
        if ($PSCmdlet.ParameterSetName -in 'PrunePlan', 'PruneApply') {
            Ensure-YamlModule
            return Invoke-ApiPruneCommand -Cmdlet 'Publish-NodeApi' -Mode $PSCmdlet.ParameterSetName `
                -ProjectRoot (Get-Location).Path -EnvFile $EnvFile -Keep $(if ($PSBoundParameters.ContainsKey('Keep')) { $Keep } else { 0 }) `
                -AutoApprove:$AutoApprove
        }

        switch ($PSCmdlet.ParameterSetName) {

            # ═══════════════════════════════════════════════════
            # INIT — Generar publish.yaml y .env.production
            # ═══════════════════════════════════════════════════
            'Init' {
                $cwd = (Get-Location).Path

                # Validar package.json
                $packageJsonPath = Join-Path $cwd "package.json"
                if (-not (Test-Path $packageJsonPath)) {
                    throw "No se encontró package.json en $cwd. Ejecute este cmdlet dentro de un proyecto Node.js."
                }

                # Detectar modo (ADR 0003): con tsconfig.json → build:true (TS);
                # sin tsconfig.json → build:false (API Node sin build, empaqueta el fuente).
                $tsconfigPath = Join-Path $cwd "tsconfig.json"
                $isBuildProject = Test-Path $tsconfigPath

                # Validar que publish.yaml no exista (ni el legacy deploy.yaml)
                $publishYamlPath = Join-Path $cwd "publish.yaml"
                if (Test-Path $publishYamlPath) {
                    throw "Ya existe publish.yaml en $cwd. Elimínelo primero si desea regenerar la configuración."
                }
                if (Test-Path (Join-Path $cwd "deploy.yaml")) {
                    throw "Existe deploy.yaml (nombre anterior) en $cwd. Renómbrelo a publish.yaml o elimínelo antes de regenerar."
                }

                # Leer package.json para mostrar información
                $pkg = Get-Content $packageJsonPath -Raw | ConvertFrom-Json
                $appName = $pkg.name
                $appVersion = $pkg.version

                Write-Host "  Proyecto:  $appName" -ForegroundColor Cyan
                Write-Host "  Versión:   $appVersion" -ForegroundColor Cyan
                Write-Host ""

                # Copiar template publish.yaml
                $templatePath = Join-Path $PSScriptRoot "..\Resources\Publish-NodeApi\templates\publish.yaml"
                if (-not (Test-Path $templatePath)) {
                    throw "Template no encontrado: $templatePath"
                }
                Copy-Item -Path $templatePath -Destination $publishYamlPath
                # Sin tsconfig.json: configurar el runtime no-build (ADR 0003).
                if (-not $isBuildProject) {
                    $yaml = Get-Content $publishYamlPath -Raw
                    $yaml = $yaml -replace 'build: true', 'build: false'
                    $yaml = $yaml -replace 'entrypoint: dist/main\.js', 'entrypoint: server.js'
                    Set-Content -Path $publishYamlPath -Value $yaml -Encoding UTF8
                    Write-Host "  Creado: publish.yaml (runtime build:false — sin tsconfig.json)" -ForegroundColor Green
                } else {
                    Write-Host "  Creado: publish.yaml (runtime build:true — TypeScript)" -ForegroundColor Green
                }

                # Env files (ADR 0004): asegurar MACSS_DEPLOY_SSH_ALIAS en .env (default: dev/pre-prod)
                # y .env.production (prod). Ambos gitignored; cada uno lleva su propio destino.
                foreach ($ef in @(
                    @{ Name = '.env';            Label = 'default (dev/pre-prod)' },
                    @{ Name = '.env.production'; Label = 'producción' }
                )) {
                    $efPath = Join-Path $cwd $ef.Name
                    $status = Add-EnvDeployKey -Path $efPath -EnvLabel $ef.Label -NodeDefaults
                    switch ($status) {
                        'created'  { Write-Host "  Creado: $($ef.Name) (con MACSS_DEPLOY_SSH_ALIAS=)" -ForegroundColor Green }
                        'appended' { Write-Host "  Actualizado: $($ef.Name) (+MACSS_DEPLOY_SSH_ALIAS=)" -ForegroundColor Green }
                        'exists'   { Write-Host "  Existe: $($ef.Name) (ya tiene MACSS_DEPLOY_SSH_ALIAS)" -ForegroundColor Yellow }
                    }
                }

                # Gitignorar los env files (patrón .env*, excepto ejemplos)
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
                Write-Host "    1. Edite .env → MACSS_DEPLOY_SSH_ALIAS=<su alias de ~/.ssh/config> + variables del entorno dev/pre-prod" -ForegroundColor DarkGray
                Write-Host "    2. Edite .env.production → MACSS_DEPLOY_SSH_ALIAS=<alias prod> + variables de producción" -ForegroundColor DarkGray
                Write-Host "    3. (modular_api) Declare el basePath en package.json: `"modularApi`": { `"basePath`": `"/api/v1`" }" -ForegroundColor DarkGray
                Write-Host "    4. Deploy: Publish-NodeApi -Apply           (usa .env)" -ForegroundColor DarkGray
                Write-Host "              Publish-NodeApi -Apply -EnvFile .env.production   (prod, explícito)" -ForegroundColor DarkGray
                Write-Host ""
            }

            # ═══════════════════════════════════════════════════
            # PUBLISH — Despliegue completo
            # ═══════════════════════════════════════════════════
            'Apply' {
                $cwd = (Get-Location).Path
                Ensure-YamlModule

                # ─── 1. Cargar helpers ───────────────────────
                . "$PSScriptRoot/../Private/PublishHelpers.ps1"
                . "$PSScriptRoot/../Private/Read-SSHConfig.ps1"

                # ─── 0. Validaciones ─────────────────────────
                $configResolution = Resolve-PublishConfigPath -ProjectRoot $cwd
                $publishYamlPath = $configResolution.Path
                $packageJsonPath = Join-Path $cwd "package.json"
                $tsconfigPath = Join-Path $cwd "tsconfig.json"
                # Env file que selecciona el entorno (ADR 0004): default .env, sobreescribible
                # con -EnvFile (p.ej. .env.production para prod). Lleva MACSS_DEPLOY_SSH_ALIAS.
                $envProdPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $cwd $EnvFile }

                if (-not $publishYamlPath) {
                    throw "No se encontró publish.yaml. Ejecute 'Publish-NodeApi -Init' primero."
                }
                if ($configResolution.IsLegacy) {
                    Deny-DeprecatedUsage -Cmdlet 'Publish-NodeApi' -What 'deploy.yaml' `
                        -UseInstead 'publish.yaml' -Since '6.0.0' `
                        -Detail "Renombre el archivo: el contenido no cambia." -Reference 'ADR 0012'
                }
                if (-not (Test-Path $packageJsonPath)) {
                    throw "No se encontró package.json en $cwd."
                }
                # tsconfig.json solo se exige en modo build:true (ADR 0003) — se valida
                # más abajo, una vez leída la configuración de runtime.
                # El env file se valida mas abajo: que sea obligatorio depende de si la
                # configuracion de runtime vive en el servidor, y eso lo declara publish.yaml.

                # ─── 2. Leer configuración ───────────────────
                # publish.yaml (server, runtime, health, api)
                $deployConfig = (Get-Content $publishYamlPath -Raw) | ConvertFrom-Yaml

                # package.json (name, version)
                $pkg = Get-Content $packageJsonPath -Raw | ConvertFrom-Json
                $appName = $pkg.name
                $appVersion = ($pkg.version -split '\+')[0]  # sin build metadata

                # ─── Runtime (ADR 0003): build (default true) + entrypoint ───
                $runtime = Resolve-NodeRuntime -PublishConfig $deployConfig
                $entrypoint = $runtime.Entrypoint
                $retention = Resolve-ReleaseRetention -PublishConfig $deployConfig   # releases.keep (ADR 0033)

                # El .env como sharedPath (ADR 0014): la configuración de runtime vive en el
                # servidor y el release la enlaza. Opt-in por proyecto.
                $envEsShared = ('.env' -in @($runtime.SharedPaths))

                # Con la configuración en el servidor, el env file local deja de aportar nada:
                # el destino puede venir del entorno (ADR 0011 del handbook) y PORT sale del
                # shared/.env. Es lo que hace desplegable la API desde un runner, donde ese
                # archivo no existe porque está gitignoreado.
                if (-not (Test-Path $envProdPath)) {
                    if (-not $envEsShared) {
                        throw "No se encontró el env file '$EnvFile' en $cwd. Sin él, la configuración de runtime " +
                              "no tiene de dónde salir: declare '.env' en runtime.sharedPaths (ADR 0014) para que " +
                              "viva en el servidor, o ejecute 'Publish-NodeApi -Init'."
                    }
                    if (-not "$($env:MACSS_DEPLOY_SSH_ALIAS)".Trim()) {
                        throw "No se encontró el env file '$EnvFile' en $cwd ni MACSS_DEPLOY_SSH_ALIAS en el entorno. " +
                              "Sin uno de los dos no hay destino de despliegue."
                    }
                }

                # tsconfig.json se exige solo en modo build:true
                if ($runtime.Build -and -not (Test-Path $tsconfigPath)) {
                    throw "No se encontró tsconfig.json en $cwd (requerido en modo build:true). Para una API sin build declare 'runtime.build: false' en publish.yaml."
                }

                # ─── Gestor de paquetes: el campo packageManager (issue #191, ADR 0034) ───
                # Antes de compilar, conectarse o subir nada: con un valor que no sea npm ni
                # pnpm >= 10 exacto, npm ignoraría el lockfile y los parches de pnpm sin avisar.
                $packageManager = Resolve-NodeApiPackageManager -ProjectRoot $cwd
                if ($packageManager.Error) { throw "Publish-NodeApi no despliega: $($packageManager.Error)" }

                # ─── Identidad de release: v{version}+{shortSha} (ADR 0003, ADR 0031) ───
                # build:true y build:false arman el artefacto desde HEAD (un clon del commit), así que
                # los dos exigen el árbol limpio, salvo -AllowDirty (despliega HEAD, marca -dirty).
                # El guard cubre lo que se archiva: el componente con npm, el repositorio entero con
                # pnpm (un lockfile o un parche sin commitear no irían en el release).
                $source = Resolve-ReleaseIdentity -FromHead -ProjectRoot $packageManager.ArchiveRoot -Version $appVersion -AllowDirty:$AllowDirty -Artifact 'El artefacto'
                $gitSha = $source.GitSha
                $release = $source.ReleaseId

                # env file (PORT + destino). ADR 0004: el destino sale de MACSS_DEPLOY_SSH_ALIAS
                # del env elegido, no de publish.yaml (que ya no lleva 'server').
                if ($envEsShared) {
                    # El puerto se decide despues de sondear el servidor: la app arranca leyendo
                    # PORT de shared/.env, asi que ese es el dato bueno (issue #83). Aqui solo se
                    # recoge lo que declare el archivo local, para poder contrastarlos.
                    $puertoLocal = if (Test-Path $envProdPath) {
                        "$((Read-DotEnv -Path $envProdPath -DefaultPort 8080).Env['PORT'])"
                    } else { '' }
                    $port = 0
                } else {
                    $envConfig = Read-DotEnv -Path $envProdPath -DefaultPort 8080
                    $port = $envConfig.Port
                }
                $server = Resolve-DeployTargetFromEnv -ProjectRoot $cwd -EnvFile $EnvFile -Cmdlet 'Publish-NodeApi'

                $processManager = if ($deployConfig.runtime -and $deployConfig.runtime.processManager) {
                    $deployConfig.runtime.processManager
                } else { 'systemd' }
                $nodeVersion = if ($deployConfig.runtime -and $deployConfig.runtime.nodeVersion) { 
                    $deployConfig.runtime.nodeVersion 
                } else { '>=18' }
                # sudo is opt-in (default rootless): the deploy user owns REMOTE_ROOT/<name>.
                $useSudo = if ($deployConfig.runtime -and ($null -ne $deployConfig.runtime.useSudo)) {
                    [bool]$deployConfig.runtime.useSudo
                } else { $false }
                $healthRetries = if ($deployConfig.health -and $deployConfig.health.retries) {
                    $deployConfig.health.retries
                } else { 6 }
                $healthInterval = if ($deployConfig.health -and $deployConfig.health.interval) {
                    $deployConfig.health.interval
                } else { 3 }
                # health.releaseField: el campo del healthcheck que dice qué release responde
                # (ADR 0027 §6). Un valor inválido falla aquí, antes de tocar el servidor.
                $releaseField = Resolve-NodeHealthReleaseField -PublishConfig $deployConfig
                # basePath del API: package.json (modularApi.basePath) > publish.yaml (api.basePath) > raiz
                $apiBasePath = Resolve-ApiBasePath -PackageJson $pkg -PublishConfig $deployConfig

                # ─── 3. Validaciones de config ───────────────
                if (-not $server) {
                    throw "No se encontró 'server:' en publish.yaml."
                }
                if ($server -eq 'your-ssh-alias') {
                    throw "publish.yaml contiene el valor de ejemplo 'your-ssh-alias'. Cambie 'server' por el alias SSH real de su servidor."
                }
                if ($processManager -notin @('systemd', 'pm2')) {
                    throw "Process manager '$processManager' no soportado. Use 'systemd' o 'pm2'."
                }
                # El env file que bash va a cargar (issue #151): antes de compilar o subir nada.
                if (-not $envEsShared) {
                    Assert-EnvFileBashSafe -EnvPath $envProdPath -EnvFile $EnvFile -Cmdlet 'Publish-NodeApi' `
                        -ProcessManager $processManager -ProjectRoot $cwd `
                        -GeneratesEcosystem ([bool]($deployConfig.runtime -and ($deployConfig.runtime.env -or $deployConfig.runtime.processes)))
                }

                # ─── 4. SSH Config ───────────────────────────
                # Se resuelve ANTES del resumen: leer ~/.ssh/config es local y no cambia nada, y
                # con la conexión a mano se puede sondear el servidor a tiempo para que lo que se
                # muestra y se confirma sea lo que realmente va a pasar (ADR 0009).
                $sshConfig = Read-SSHConfig -HostAlias $server
                $user = $sshConfig.User
                $ip = $sshConfig.HostName
                $sshPort = $sshConfig.Port
                $privateKeyPath = $sshConfig.IdentityFile

                # ─── Constantes remotas ──────────────────────
                $remoteRoot = "/opt/app"
                $releaseDir = "$remoteRoot/$appName/releases/$release"
                $currentLink = "$remoteRoot/$appName/current"
                $workingDir = "$currentLink"
                $tarballName = "${appName}-${release}.tar.gz"
                $remoteTarball = "/tmp/$tarballName"
                $remoteEnvFile = "/tmp/${appName}.env.production"

                # ─── Contrato de configuración y puerto (issues #79 y #83) ───
                # Con el .env en shared/, el archivo persiste entre releases: una versión que
                # introduzca una variable nueva se desplegaría en verde y fallaría en runtime. Y
                # el puerto tiene que salir de la misma configuración que la app va a leer, o el
                # healthcheck sondea un puerto donde la app no escucha.
                #
                # Un solo viaje al servidor: el sondeo trae los nombres de las claves y, por
                # excepción declarada, el valor de PORT.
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

                # ─── Node: el major del build y el del servidor (ADR 0031) ───
                # npm ci compila los módulos nativos con el node del entorno de build, con build:true
                # y con build:false. Con otro major que el del servidor, un addon que no sea N-API no
                # carga. Se vuelve a leer aquí aunque el plan ya lo haya mostrado: puede estar viejo.
                # El node del servidor se busca como al arrancar la app (nvm si existe, luego el PATH).
                $isWindowsHost = ($env:OS -eq 'Windows_NT')
                $buildEnv = Get-NodeApiBuildEnvironment
                if ($buildEnv.Error) { throw "Publish-NodeApi no despliega: $($buildEnv.Error)" }
                $buildStrategy = $buildEnv.Strategy
                $buildDistro = $buildEnv.Distro
                $buildWhere = $buildEnv.Where
                $serverNode = ConvertFrom-NodeVersionOutput -Lines @(Invoke-RemoteScriptCapture -ScriptContent (New-NodeVersionProbeScript -LoadNvm) `
                    -User $user -IP $ip -Port $sshPort -KeyPath $privateKeyPath -ScriptPrefix 'psdevops_nodever_nodeapi_')
                $nodeCheck = Get-NodeApiNodeMajorCheck -BuildNode (Get-NodeApiBuildNodeVersion -Strategy $buildStrategy -Distro $buildDistro) `
                    -ServerNode $serverNode -BuildWhere $buildWhere -Server $server -User $user

                Write-Host "  Proyecto:   $appName" -ForegroundColor Cyan
                Write-Host "  Release:    $release" -ForegroundColor Cyan
                Write-Host "  Runtime:    $(if ($runtime.Build) { 'build (TypeScript)' } else { 'no-build (source)' }) → $entrypoint" -ForegroundColor Cyan
                Write-Host "  Origen:     $(Get-NodeApiOriginText -Commit $source.Commit -Location $buildEnv.Location -PackageManager $packageManager)" -ForegroundColor Cyan
                Write-Host "  Node:       $($nodeCheck.Versions)" -ForegroundColor $(if ($nodeCheck.Level -eq 'ok') { 'Cyan' } else { 'Red' })
                $npmrcWarning = Get-NodeApiUntrackedNpmrc -ProjectRoot $cwd -BuildWhere $buildWhere
                if ($npmrcWarning) {
                    Write-Host "  AVISO:      $npmrcWarning" -ForegroundColor Yellow
                }
                if (@($runtime.SharedPaths).Count -gt 0) {
                    Write-Host "  Shared:     $(@($runtime.SharedPaths) -join ', ') (symlink desde shared/, no versionado)" -ForegroundColor Cyan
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
                $identidad = Get-NodeReleaseIdentityRow -ReleaseField $releaseField -Release $release
                Write-Host "  Identidad:  $($identidad.Text)" -ForegroundColor $(if ($identidad.Level -eq 'ok') { 'Cyan' } else { 'Yellow' })
                if ($retention -ge 2) {
                    Write-Host "  Retención:  conservar $retention releases; los que sobran se borran después del healthcheck" -ForegroundColor Cyan
                }
                Write-Host ""

                # Antes de confirmar, compilar o subir nada.
                if ($nodeCheck.Level -eq 'error') {
                    throw "Publish-NodeApi no despliega: $($nodeCheck.Text)"
                }
                # El ecosystem de pm2: cada app con cwd en current (#148). Un .js/.cjs lo revisa el
                # servidor, antes de mover current.
                $ecoCheck = Get-NodeApiEcosystemCheck -ProjectRoot $cwd -PublishConfig $deployConfig `
                    -ProcessManager $processManager -AppName $appName -Entrypoint $entrypoint -Current $currentLink
                if ($ecoCheck.Level -eq 'error') {
                    throw "Publish-NodeApi no despliega: $($ecoCheck.Text)"
                }
                if ($ecoCheck.Level -ne 'none') {
                    Write-Host "  Ecosystem:  $($ecoCheck.Text)" -ForegroundColor Cyan
                    Write-Host ""
                }

                # ─── Confirmation (ADR 0002): the summary above is the plan; confirm before applying. ───
                if (-not (Confirm-MacssChange -Action "Deploy $appName $release to '$server' ($processManager)" -AutoApprove:$AutoApprove)) {
                    Write-Host "  Apply cancelled." -ForegroundColor Yellow
                    return
                }

                # ─── 5. Preparar artefactos (ADR 0031, ADR 0034) ───────
                # build:true y build:false arman el artefacto igual: un clon superficial de HEAD,
                # con su .git, en un directorio temporal de Linux (WSL en Windows, ext4 y no
                # /mnt/c), y ahí npm ci / npm run build / npm ci --omit=dev, o con pnpm
                # pnpm install --frozen-lockfile / pnpm run build / pnpm deploy --prod. La carpeta del
                # proyecto solo se lee: su node_modules y su dist no se tocan (issue #189), y los
                # módulos nativos salen compilados para Linux. Antes de subir se verifica el
                # entrypoint.
                $localTarball = Join-Path ([System.IO.Path]::GetTempPath()) $tarballName
                $buildMode = if ($runtime.Build) { 'build' } else { 'source' }
                Write-Host "  Armando el artefacto desde $($source.Commit) en $($buildEnv.Location)..." -ForegroundColor Cyan
                Invoke-NodeApiLinuxBuild -PackageManager $packageManager -Mode $buildMode -Entrypoint $entrypoint `
                    -OutTarball $localTarball -IsWindowsHost $isWindowsHost
                Write-Host "    Artefacto listo — la carpeta del proyecto no se tocó" -ForegroundColor Green

                $tarSize = [math]::Round((Get-Item $localTarball).Length / 1MB, 1)
                Write-Host "  Tarball: $tarballName ($($tarSize) MB)" -ForegroundColor Green

                try {
                    # ─── 7. SCP: subir tarball + .env ────────
                    Write-Host "  Subiendo archivos a $ip..." -ForegroundColor Cyan

                    # Subir tarball
                    Invoke-RemoteCopy -LocalPath $localTarball -RemotePath $remoteTarball `
                                      -User $user -IP $ip -Port $sshPort -KeyPath $privateKeyPath `
                                      -Descripcion 'el tarball del release'
                    Write-Host "    Tarball subido" -ForegroundColor Green

                    # Subir el env como .env del release (LF para bash en Linux). ADR 0004: se
                    # quitan las claves MACSS_DEPLOY_* (metadato deploy-time) para no contaminar
                    # el runtime env de la app.
                    #
                    # Salvo que el .env sea un sharedPath (issue #79): entonces vive en el
                    # servidor, el release lo enlaza como cualquier otro secreto, y subirlo
                    # desde aquí volvería a atar la configuración de producción a esta máquina.
                    if ($envEsShared) {
                        Write-Host "    .env: sharedPath, se enlaza desde shared/ (no se sube)" -ForegroundColor Cyan
                    } else {
                        $envContent = (Remove-DeployOnlyEnvKeys -Lines @(Get-Content $envProdPath)) -join "`n"
                        $tmpEnvPath = New-UnixTempFile -Content $envContent -Prefix "psdevops_env_"
                        Invoke-RemoteCopy -LocalPath $tmpEnvPath -RemotePath $remoteEnvFile `
                                          -User $user -IP $ip -Port $sshPort -KeyPath $privateKeyPath `
                                          -Descripcion 'el env del release'
                        Write-Host "    $EnvFile subido como .env (LF, sin MACSS_DEPLOY_*)" -ForegroundColor Green
                    }

                    # ─── 7b. Ecosystem pm2 generado (ADR 0005: config-as-data) ───
                    # Si el supervisor es pm2 y el proyecto declara runtime.env o
                    # runtime.processes, se renderiza un ecosystem.config.json (pm2 lo carga
                    # nativo, sin trampa CJS/ESM) que viaja por el mismo riel que el .env.
                    # Opt-in: sin esas claves no se genera (retrocompat con ecosystem.config.
                    # {cjs,js} a mano o Direct path single-process).
                    $rtEnv = if ($deployConfig.runtime) { $deployConfig.runtime.env } else { $null }
                    $rtProcs = if ($deployConfig.runtime) { $deployConfig.runtime.processes } else { $null }
                    if ($processManager -eq 'pm2' -and ($rtEnv -or $rtProcs)) {
                        $rtRestart = if ($deployConfig.runtime.restart) { [string]$deployConfig.runtime.restart } else { 'always' }
                        $rtDelay = if ($deployConfig.runtime.restartDelaySec) { [int]$deployConfig.runtime.restartDelaySec } else { 5 }
                        $ecoJson = New-Pm2EcosystemJson -AppName $appName -Entrypoint $entrypoint `
                            -RuntimeEnv $rtEnv -Processes $rtProcs -Restart $rtRestart -RestartDelaySec $rtDelay `
                            -WorkingDir $workingDir
                        $tmpEcoPath = New-UnixTempFile -Content $ecoJson -Prefix "psdevops_eco_"
                        $remoteEcoFile = "/tmp/${appName}.ecosystem.json"
                        Invoke-RemoteCopy -LocalPath $tmpEcoPath -RemotePath $remoteEcoFile `
                                          -User $user -IP $ip -Port $sshPort -KeyPath $privateKeyPath `
                                          -Descripcion 'el ecosystem.config.json generado'
                        $procCount = if ($rtProcs) { @($rtProcs).Count } else { 1 }
                        Write-Host "    ecosystem.config.json generado ($procCount proceso(s), config-as-data)" -ForegroundColor Green
                    }

                    # ─── 8. Instalar release ─────────────────
                    Write-Host "  Instalando release $release..." -ForegroundColor Cyan

                    # Con Release-Lib.sh antepuesto: toma el bloqueo de la app y registra el
                    # despliegue en <app>/.macss/history (ADR 0026).
                    $installScript = Get-ReleaseScript -ScriptName "Install-NodeApi.sh" -Placeholders @{
                        '__NAME__'          = $appName
                        '__VERSION__'       = $appVersion
                        '__REMOTE_ROOT__'   = $remoteRoot
                        '__NODE_VERSION__'  = $nodeVersion
                        '__USER__'          = $user
                        '__USE_SUDO__'      = ($(if ($useSudo) { '1' } else { '0' }))
                        '__ENTRYPOINT__'    = $entrypoint
                        '__RELEASE_ID__'    = $release
                        '__GIT_SHA__'       = $gitSha
                        '__SHARED_PATHS__'  = (@($runtime.SharedPaths) -join ' ')
                        '__ACTOR__'         = (Get-MacssActor)
                        '__PROCESS_MANAGER__' = $processManager
                        # El major de Node del build (ADR 0031): -RollbackTo lo compara con el que corre.
                    }

                    $exitCode = Invoke-RemoteScript -ScriptContent $installScript `
                                                    -User $user -IP $ip -Port $sshPort `
                                                    -KeyPath $privateKeyPath `
                                                    -ScriptPrefix "psdevops_install_nodeapi_"

                    if ($exitCode -eq 9) {
                        throw "No se instaló: bash no puede cargar el .env del release (pm2 sin ecosystem lo carga con 'set -a; . .env'; la salida anterior dice la línea y la clave). 'current' no se movió. Corrija el archivo (en shared/, con -PushShared, si es un sharedPath) y repita."
                    }
                    if ($exitCode -eq 75) {
                        throw "No se instaló: otra operación (despliegue o rollback) está en curso en $remoteRoot/$appName. Espere a que termine y repita."
                    }
                    if ($exitCode -eq 7) {
                        throw "No se instaló: el ecosystem del release no declara un cwd dentro de $currentLink en cada app, o tiene el script en releases/ (la salida anterior dice cuál y cómo corregirlo). 'current' no se movió."
                    }
                    if ($exitCode -eq 8) {
                        throw "No se instaló: no se pudo evaluar el ecosystem del release para revisar el cwd de sus apps (la salida anterior dice por qué). 'current' no se movió."
                    }
                    if ($exitCode -ne 0) {
                        throw "Instalación falló con código $exitCode. Revise la salida anterior."
                    }

                    # ─── 9. Gestionar proceso ────────────────
                    Write-Host "  Configurando $processManager..." -ForegroundColor Cyan

                    # El mismo script que usa -RollbackTo: proceso desde 'current' (#110).
                    $manageScript = New-NodeProcessScript -AppDir "$remoteRoot/$appName" -Name $appName `
                        -ProcessManager $processManager -Entrypoint $entrypoint -Port $port.ToString() -User $user

                    $exitCode = Invoke-RemoteScript -ScriptContent $manageScript `
                                                    -User $user -IP $ip -Port $sshPort `
                                                    -KeyPath $privateKeyPath `
                                                    -ScriptPrefix "psdevops_manage_nodeapi_"

                    if ($exitCode -in 7, 8) {
                        throw "Configuración de ${processManager}: el ecosystem de current no pasó la revisión de cwd (#148; la salida anterior dice por qué). pm2 no se tocó: los procesos siguen corriendo el release anterior, aunque 'current' ya apunta al nuevo."
                    }
                    if ($exitCode -ne 0) {
                        throw "Configuración de $processManager falló con código $exitCode"
                    }

                    # ─── 10. Healthcheck ─────────────────────
                    # El mismo del rollback: health.retries / health.interval y, con
                    # health.releaseField, la respuesta tiene que decir el release recién instalado.
                    $healthUrl = "http://127.0.0.1:$port$apiBasePath/health"
                    Write-Host "  Verificando: $healthUrl" -ForegroundColor Cyan
                    $health = Invoke-NodeHealthcheck -Port $port.ToString() -BasePath $apiBasePath `
                        -Retries $healthRetries -Interval $healthInterval -ReleaseField $releaseField -Release $release `
                        -Ssh @{ User = $user; IP = $ip; Port = $sshPort; KeyPath = $privateKeyPath }
                    $healthUrl = $health.Url

                    if ($health.Level -ne 'ok') {
                        $logCmd = if ($processManager -eq 'pm2') {
                            "pm2 logs $appName --lines 50"
                        } else {
                            "journalctl -u $appName --no-pager -n 50"
                        }
                        # 'el healthcheck falló en <url>' o '<url> responde con <campo>=..., pero ...'
                        $why = if ($health.Text -like 'http*') { "Healthcheck: $($health.Text)" }
                               else { $health.Text.Substring(0, 1).ToUpper() + $health.Text.Substring(1) }
                        throw "$why. Revise logs con: ssh $user@$ip '$logCmd'"
                    }
                    Write-Host "  $($health.Text)" -ForegroundColor Green

                    # ─── 11. Retención (ADR 0033): solo con healthcheck OK; un fallo es un aviso ─
                    $pruneTarget = New-ApiPruneTarget -Cmdlet 'Publish-NodeApi' -Name $appName -Entrypoint $entrypoint `
                        -ProcessManager $processManager -UseSudo $useSudo -Server $server -EnvFile $EnvFile -Ssh $sshConfig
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
                    # Limpiar archivos temporales locales
                    Remove-Item -LiteralPath $localTarball -ErrorAction SilentlyContinue
                    if ($tmpEnvPath) { Remove-Item -LiteralPath $tmpEnvPath -ErrorAction SilentlyContinue }
                }
            }

            # ═══════════════════════════════════════════════════
            # DEPLOY REPORT — Reporte pre-deploy (dry-run)
            # ═══════════════════════════════════════════════════
            'Plan' {
                $cwd = (Get-Location).Path
                Ensure-YamlModule

                # ─── 1. Cargar helpers ───────────────────────
                . "$PSScriptRoot/../Private/PublishHelpers.ps1"
                . "$PSScriptRoot/../Private/Read-SSHConfig.ps1"

                # ─── 0. Validaciones ─────────────────────────
                $packageJsonPath = Join-Path $cwd "package.json"
                $configResolution = Resolve-PublishConfigPath -ProjectRoot $cwd
                $publishYamlPath = $configResolution.Path
                # Env file que selecciona el entorno (ADR 0004): default .env, -EnvFile lo pisa.
                $envProdPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $cwd $EnvFile }

                if (-not (Test-Path $packageJsonPath)) {
                    throw "No se encontró package.json en $cwd."
                }
                if (-not $publishYamlPath) {
                    throw "No se encontró publish.yaml. Ejecute 'Publish-NodeApi -Init' primero."
                }
                if ($configResolution.IsLegacy) {
                    Deny-DeprecatedUsage -Cmdlet 'Publish-NodeApi' -What 'deploy.yaml' `
                        -UseInstead 'publish.yaml' -Since '6.0.0' `
                        -Detail "Renombre el archivo: el contenido no cambia." -Reference 'ADR 0012'
                }
                # El env file se valida mas abajo: que sea obligatorio depende de si la
                # configuracion de runtime vive en el servidor, y eso lo declara publish.yaml.

                # ─── 2. Leer configuración ───────────────────
                $packageJson = Get-Content $packageJsonPath -Raw | ConvertFrom-Json
                $appName = $packageJson.name
                $appVersion = ($packageJson.version -split '\+')[0]

                $deployConfig = Get-Content $publishYamlPath -Raw | ConvertFrom-Yaml
                $releaseField = Resolve-NodeHealthReleaseField -PublishConfig $deployConfig

                # Runtime + release id (ADR 0003): mismo cálculo que -Apply.
                $runtime = Resolve-NodeRuntime -PublishConfig $deployConfig
                $entrypoint = $runtime.Entrypoint
                $retention = Resolve-ReleaseRetention -PublishConfig $deployConfig   # releases.keep (ADR 0033)

                # Mismo criterio que -Apply: con la configuración en el servidor, el env file
                # local deja de ser obligatorio. Un plan que exija un archivo que el apply ya no
                # necesita miente sobre lo que va a pasar (ADR 0009).
                $envEsSharedPlan = ('.env' -in @($runtime.SharedPaths))
                if (-not (Test-Path $envProdPath)) {
                    if (-not $envEsSharedPlan) {
                        throw "No se encontró el env file '$EnvFile' en $cwd. Sin él, la configuración de runtime " +
                              "no tiene de dónde salir: declare '.env' en runtime.sharedPaths (ADR 0014) para que " +
                              "viva en el servidor, o ejecute 'Publish-NodeApi -Init'."
                    }
                    if (-not "$($env:MACSS_DEPLOY_SSH_ALIAS)".Trim()) {
                        throw "No se encontró el env file '$EnvFile' en $cwd ni MACSS_DEPLOY_SSH_ALIAS en el entorno. " +
                              "Sin uno de los dos no hay destino de despliegue."
                    }
                }

                # El gestor de paquetes (ADR 0034): un valor no admitido es un bloqueante del plan.
                $packageManager = Resolve-NodeApiPackageManager -ProjectRoot $cwd

                # Mismo cálculo que -Apply (ADR 0031): el release sale de HEAD; con el árbol sucio
                # el plan no falla, marca -dirty y avisa lo que hará -Apply. Con pnpm, el árbol es
                # el repositorio entero.
                $source = Resolve-ReleaseIdentity -FromHead -ProjectRoot $packageManager.ArchiveRoot -Version $appVersion -Lenient
                $release = $source.ReleaseId

                # Dónde se arma el artefacto. Si no se puede (Windows sin WSL, macOS), el plan lo dice
                # en vez de fallar: es lo que -Apply necesitaría y no tendría.
                $buildEnv = Get-NodeApiBuildEnvironment
                $buildStrategy = $buildEnv.Strategy
                $buildDistro = $buildEnv.Distro
                $buildLocationError = $buildEnv.Error
                $buildLocation = $buildEnv.Location
                # El node del build, para compararlo con el del servidor (que sale del sondeo).
                $buildWhere = $buildEnv.Where
                # Un .npmrc que no está en el commit: el build no lo ve.
                $npmrcWarning = Get-NodeApiUntrackedNpmrc -ProjectRoot $cwd -BuildWhere $buildWhere
                $buildNode = if ($buildLocationError) { $null } else { Get-NodeApiBuildNodeVersion -Strategy $buildStrategy -Distro $buildDistro }

                # env file (PORT + destino). ADR 0004: destino desde MACSS_DEPLOY_SSH_ALIAS.
                if ($envEsSharedPlan) {
                    $puertoLocal = if (Test-Path $envProdPath) {
                        "$((Read-DotEnv -Path $envProdPath -DefaultPort 8080).Env['PORT'])"
                    } else { '' }
                    $port = 0   # sale del sondeo, como en -Apply
                } else {
                    $envConfig = Read-DotEnv -Path $envProdPath -DefaultPort 8080
                    $port = $envConfig.Port
                }
                $server = Resolve-DeployTargetFromEnv -ProjectRoot $cwd -EnvFile $EnvFile -Cmdlet 'Publish-NodeApi'

                $processManager = if ($deployConfig.runtime -and $deployConfig.runtime.processManager) {
                    $deployConfig.runtime.processManager
                } else { 'systemd' }

                $apiBasePath = Resolve-ApiBasePath -PackageJson $packageJson -PublishConfig $deployConfig

                # ─── 3. Validaciones de config ───────────────
                if ($server -eq 'your-ssh-alias') {
                    throw "publish.yaml contiene el valor de ejemplo 'your-ssh-alias'. Cambie 'server' por el alias SSH real de su servidor."
                }

                # ─── 4. SSH Config ───────────────────────────
                $sshConfig = Read-SSHConfig -HostAlias $server
                $user = $sshConfig.User
                $ip = $sshConfig.HostName
                $sshPort = $sshConfig.Port
                $privateKeyPath = $sshConfig.IdentityFile

                $remoteRoot = "/opt/app"

                Write-Host "  Modo: SOLO REPORTE (no se realizarán cambios)" -ForegroundColor Yellow
                Write-Host ""
                Write-Host "  ─── Configuración local ───" -ForegroundColor Cyan
                Write-Host "  Proyecto:   $appName" -ForegroundColor White
                Write-Host "  Release:    $release" -ForegroundColor White
                Write-Host "  Runtime:    $(if ($runtime.Build) { 'build (TypeScript)' } else { 'no-build (source)' }) → $entrypoint" -ForegroundColor White
                if (-not $source.InGitRepo) {
                    Write-Host "  BLOQUEANTE: $cwd no es un repositorio git con commits: -Apply arma el artefacto desde un clon de HEAD y no procederá" -ForegroundColor Red
                } elseif (-not $packageManager.Error) {
                    Write-Host "  Origen:     $(Get-NodeApiOriginText -Commit $source.Commit -Location $buildLocation -PackageManager $packageManager)" -ForegroundColor White
                }
                if ($packageManager.Error) {
                    Write-Host "  BLOQUEANTE: $($packageManager.Error) -Apply no procederá." -ForegroundColor Red
                }
                if ($source.Dirty) {
                    $tree = if ($packageManager.Name -eq 'pnpm') { 'el repositorio tiene cambios sin commitear (con pnpm se archiva entero)' } else { 'el árbol tiene cambios sin commitear' }
                    Write-Host "  AVISO:      ${tree}: no van en el release, y -Apply no procederá sin -AllowDirty (el release se marcaría -dirty)" -ForegroundColor Yellow
                }
                if ($buildLocationError) {
                    Write-Host "  BLOQUEANTE: $buildLocationError" -ForegroundColor Red
                }
                if ($npmrcWarning) {
                    Write-Host "  AVISO:      $npmrcWarning" -ForegroundColor Yellow
                }
                Write-Host "  Servidor:   $server ($ip)" -ForegroundColor White
                Write-Host "  Proceso:    $processManager" -ForegroundColor White
                if (-not $envEsSharedPlan) {
                    Write-Host "  Puerto:     $port" -ForegroundColor White
                    Show-EnvFileBashCheck -EnvPath $envProdPath -EnvFile $EnvFile -ProcessManager $processManager -ProjectRoot $cwd `
                        -GeneratesEcosystem ([bool]($deployConfig.runtime -and ($deployConfig.runtime.env -or $deployConfig.runtime.processes)))
                }
                # Con la configuración en el servidor, el puerto no es un dato local: se muestra
                # abajo, junto al resto de lo que se sondeó.
                if ($apiBasePath) {
                    Write-Host "  BasePath:   $apiBasePath (healthcheck: $apiBasePath/health)" -ForegroundColor White
                }
                $identidad = Get-NodeReleaseIdentityRow -ReleaseField $releaseField -Release $release
                Write-Host "  Identidad:  $($identidad.Text)" -ForegroundColor $(if ($identidad.Level -eq 'ok') { 'White' } else { 'Yellow' })
                # El ecosystem de pm2 (#148): -Apply no procede si una app no tiene cwd en current.
                $ecoCheck = Get-NodeApiEcosystemCheck -ProjectRoot $cwd -PublishConfig $deployConfig `
                    -ProcessManager $processManager -AppName $appName -Entrypoint $entrypoint -Current "$remoteRoot/$appName/current"
                if ($ecoCheck.Level -eq 'error') {
                    Write-Host "  Ecosystem:  BLOQUEANTE: $($ecoCheck.Text) -Apply no procederá." -ForegroundColor Red
                } elseif ($ecoCheck.Level -ne 'none') {
                    Write-Host "  Ecosystem:  $($ecoCheck.Text)" -ForegroundColor White
                }
                Write-Host ""

                # ─── 5. Consultar estado del servidor ────────
                Write-Host "  ─── Estado del servidor ───" -ForegroundColor Cyan

                # Chequeo de sharedPaths (estado por path) inyectado en el reporte remoto.
                # Mismo criterio de "usable" que Install-NodeApi.sh (existe + no vacío).
                $sharedDirPlan = "$remoteRoot/$appName/shared"
                $sharedCheckBlock = ""
                foreach ($sp in @($runtime.SharedPaths)) {
                    $sharedCheckBlock += @"

if [ ! -e "$sharedDirPlan/$sp" ]; then echo "SHARED:${sp}:missing"
elif [ -f "$sharedDirPlan/$sp" ]; then { [ -s "$sharedDirPlan/$sp" ] && echo "SHARED:${sp}:ok"; } || echo "SHARED:${sp}:empty"
elif [ -n "`$(find "$sharedDirPlan/$sp" -type f -size +0c -print -quit 2>/dev/null)" ]; then echo "SHARED:${sp}:ok"
else echo "SHARED:${sp}:empty"; fi
"@
                }

                # Contrato de configuración (#79) y puerto (#83): solo si el .env es un
                # sharedPath. Viajan en el mismo sondeo que el resto del reporte, en vez de abrir
                # un segundo ssh. De PORT sale el valor, por excepción declarada: es el único que
                # el despliegue necesita conocer y no es un secreto.
                $envKeysBlock = if ($envEsSharedPlan) {
                    New-RemoteEnvKeysScript -SharedEnvPath "$remoteRoot/$appName/shared/.env" -ValueKeys @('PORT')
                } else { "" }

                $reportScript = @"
#!/bin/bash
# Versión actual (symlink current)
if [ -L "$remoteRoot/$appName/current" ]; then
    CURRENT=`$(readlink "$remoteRoot/$appName/current" | xargs basename)
    echo "CURRENT:`$CURRENT"
else
    echo "CURRENT:none"
fi

# Release destino ya existe?
if [ -d "$remoteRoot/$appName/releases/$release" ]; then
    echo "RELEASE:exists"
else
    echo "RELEASE:new"
fi

# Estado del servicio (el sondeo lo genera el módulo: resuelve el binario igual que el
# despliegue, y distingue "no pude comprobarlo" de "no hay servicio" — issue #78)
$(New-NodeServiceProbeScript -ProcessManager $(if ($processManager -eq 'systemd') { 'systemd' } else { 'pm2' }) -AppName $appName)

# Node con el que arranca la app: como Install-NodeApi.sh y Manage-NodeProcess.sh, nvm si
# existe y luego el PATH (ADR 0031: su major tiene que ser el del build)
$(New-NodeVersionProbeScript -LoadNvm)
$sharedCheckBlock
$envKeysBlock
"@

                $tmpLocal = New-UnixTempFile -Content $reportScript -Prefix "psdevops_report_nodeapi_"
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

                # Parsear salida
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

                # Node del build vs node del servidor (ADR 0031): -Apply no procede si difieren.
                $nodeCheck = Get-NodeApiNodeMajorCheck -BuildNode $buildNode -ServerNode (ConvertFrom-NodeVersionOutput -Lines $output) `
                    -BuildWhere $buildWhere -Server $server -User $user
                switch ($nodeCheck.Level) {
                    'ok'   { Write-Host "  Node:       $($nodeCheck.Versions): $($nodeCheck.Text)" -ForegroundColor White }
                    default {
                        Write-Host "  Node:       $($nodeCheck.Versions)" -ForegroundColor Red
                        Write-Host "  BLOQUEANTE: $($nodeCheck.Text)" -ForegroundColor Red
                        Write-Host "  -Apply no procederá." -ForegroundColor Red
                    }
                }

                # Estado de sharedPaths (para saber si hay que correr -PushShared antes de -Apply)
                if (@($runtime.SharedPaths).Count -gt 0) {
                    Write-Host ""
                    Write-Host "  ─── sharedPaths (runtime.sharedPaths) ───" -ForegroundColor Cyan
                    foreach ($sp in @($runtime.SharedPaths)) {
                        switch ($sharedStatuses[$sp]) {
                            'ok'      { Write-Host "  ${sp}: OK (presente en shared/)" -ForegroundColor Green }
                            'empty'   { Write-Host "  ${sp}: VACÍO -> corre 'Publish-NodeApi -PushShared'" -ForegroundColor Red }
                            'missing' { Write-Host "  ${sp}: FALTA -> corre 'Publish-NodeApi -PushShared' antes de -Apply" -ForegroundColor Red }
                            default   { Write-Host "  ${sp}: (estado desconocido)" -ForegroundColor Yellow }
                        }
                    }
                }

                # ─── Contrato de configuración (issue #79) ───
                # .env.example está versionado, así que viaja con el código: es lo único que
                # puede decir qué variables necesita ESTA release. shared/.env persiste entre
                # releases, así que sin esta comparación una variable nueva se descubre en
                # runtime. Solo se comparan nombres; el sondeo corta los valores en el servidor.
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

                    # El puerto sale de la configuración que la app va a leer (issue #83). Si el
                    # archivo local declara otro, el plan lo dice: sondear un puerto donde la app
                    # no escucha da un rojo sin causa o, peor, un verde sin fundamento.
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
                    $useSudoPlan = [bool]($deployConfig.runtime -and ($null -ne $deployConfig.runtime.useSudo) -and [bool]$deployConfig.runtime.useSudo)
                    $pruneTarget = New-ApiPruneTarget -Cmdlet 'Publish-NodeApi' -Name $appName -Entrypoint $entrypoint `
                        -ProcessManager $processManager -UseSudo $useSudoPlan -Server $server -EnvFile $EnvFile -Ssh $sshConfig
                    $pruneSelection = Show-ReleasePrunePreview -Target $pruneTarget -Keep $retention -Release $release
                }

                # ─── 6. Acciones que realizará -Apply ──────
                # Lista derivada de la config real (no genérica): el paso de build y el
                # archivo de entorno reflejan runtime.build y -EnvFile efectivamente resueltos.
                $acciones = if ($packageManager.Error) {
                    @("Armar el artefacto: no se puede con ese packageManager (ver el BLOQUEANTE)")
                } else {
                    @(Get-NodeApiBuildPlanSteps -Build $runtime.Build -Commit $source.Commit `
                        -Location $buildLocation -Entrypoint $entrypoint -PackageManager $packageManager)
                }
                # Lo que el plan anuncia tiene que ser lo que apply hace: con el .env en shared/
                # ya no se sube nada de configuración desde esta máquina.
                if ($envEsSharedPlan) {
                    $acciones += "Subir tar.gz a ${ip}:/tmp/ (el .env NO se sube: se enlaza desde shared/)"
                } else {
                    $acciones += "Subir tar.gz + '$EnvFile' (se instala como .env en el release) a ${ip}:/tmp/"
                }
                $acciones += "Instalar en ${remoteRoot}/${appName}/releases/${release}/"
                if (@($runtime.SharedPaths).Count -gt 0) {
                    $acciones += "Enlazar sharedPaths [$(@($runtime.SharedPaths) -join ', ')] desde shared/ (falla si no están staged)"
                }
                $acciones += "Actualizar symlink current -> $release (en un solo paso) y registrarlo en .macss/history"
                $acciones += "Configurar/reiniciar servicio ($processManager)"
                $acciones += "Healthcheck en http://127.0.0.1:$port$apiBasePath/health" +
                    $(if ($releaseField) { ", que tiene que responder $releaseField=$release (health.releaseField)" } else { '' })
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

                . "$PSScriptRoot/../Private/PublishHelpers.ps1"
                . "$PSScriptRoot/../Private/Read-SSHConfig.ps1"

                # ─── Config ──────────────────────────────────
                $configResolution = Resolve-PublishConfigPath -ProjectRoot $cwd
                $publishYamlPath = $configResolution.Path
                $packageJsonPath = Join-Path $cwd "package.json"
                $envProdPath = if ([System.IO.Path]::IsPathRooted($EnvFile)) { $EnvFile } else { Join-Path $cwd $EnvFile }

                if (-not $publishYamlPath) { throw "No se encontró publish.yaml. Ejecute 'Publish-NodeApi -Init' primero." }
                if (-not (Test-Path $packageJsonPath)) { throw "No se encontró package.json en $cwd." }
                if (-not (Test-Path $envProdPath)) { throw "No se encontró el env file '$EnvFile' en $cwd." }

                $deployConfig = (Get-Content $publishYamlPath -Raw) | ConvertFrom-Yaml
                $pkg = Get-Content $packageJsonPath -Raw | ConvertFrom-Json
                $appName = $pkg.name

                $runtime = Resolve-NodeRuntime -PublishConfig $deployConfig
                $sharedList = @($runtime.SharedPaths)
                if ($sharedList.Count -eq 0) {
                    throw "publish.yaml no declara runtime.sharedPaths; no hay nada que subir."
                }

                # Destino (mismo mecanismo que -Apply): MACSS_DEPLOY_SSH_ALIAS del env elegido.
                $envConfig = Read-DotEnv -Path $envProdPath -DefaultPort 8080
                $server = Resolve-DeployTargetFromEnv -ProjectRoot $cwd -EnvFile $EnvFile -Cmdlet 'Publish-NodeApi'

                $sshConfig = Read-SSHConfig -HostAlias $server
                $user = $sshConfig.User
                $ip = $sshConfig.HostName
                $sshPort = $sshConfig.Port
                $privateKeyPath = $sshConfig.IdentityFile

                $remoteRoot = "/opt/app"
                $sharedDir = "$remoteRoot/$appName/shared"

                # ─── Validación local: cada sharedPath debe existir y no estar vacío ───
                # El origen del '.env' no es el '.env' local sino el env file elegido (ADR 0004:
                # -EnvFile selecciona el entorno). Sin esto, '-PushShared -EnvFile
                # .env.production' subiría la configuración de desarrollo a producción.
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
                    Assert-EnvFileBashSafe -EnvPath $envProdPath -EnvFile $EnvFile -Cmdlet 'Publish-NodeApi -PushShared' `
                        -Refusal 'no sube el .env' -ProcessManager $(if ($deployConfig.runtime -and $deployConfig.runtime.processManager) { "$($deployConfig.runtime.processManager)" } else { 'systemd' }) `
                        -ProjectRoot $cwd `
                        -GeneratesEcosystem ([bool]($deployConfig.runtime -and ($deployConfig.runtime.env -or $deployConfig.runtime.processes)))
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

                # ─── Reporte (tipo plan) ─────────────────────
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

                # ─── Confirmación (ADR 0002) ─────────────────
                if (-not (Confirm-MacssChange -Action "Push shared [$($sharedList -join ', ')] a '$server' ($ip), reemplazo limpio" -AutoApprove:$AutoApprove)) {
                    Write-Host "  PushShared cancelado." -ForegroundColor Yellow
                    return
                }

                # ─── Empaquetar el contenido local de los sharedPaths ───
                # Se arma un staging en vez de tarear el proyecto directamente, porque el '.env'
                # que va al servidor no es un archivo del proyecto: sale del env file elegido y
                # sin las claves MACSS_DEPLOY_* (metadato de despliegue, no configuración de la
                # app). Es la misma limpieza que -Apply hacía al subirlo.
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

                    $tarCmd = "tar -czf `"$localTarball`" -C `"$staging`" $($sharedList -join ' ')"
                    Invoke-Expression $tarCmd 2>&1 | Out-Null
                } finally {
                    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
                }
                if (-not (Test-Path $localTarball)) { throw "Error al empaquetar los sharedPaths." }

                try {
                    Write-Host "  Subiendo shared a $ip..." -ForegroundColor Cyan
                    Invoke-RemoteCopy -LocalPath $localTarball -RemotePath $remoteTarball `
                                      -User $user -IP $ip -Port $sshPort -KeyPath $privateKeyPath `
                                      -Descripcion 'el tarball de sharedPaths'

                    $useSudo = if ($deployConfig.runtime -and ($null -ne $deployConfig.runtime.useSudo)) {
                        [bool]$deployConfig.runtime.useSudo
                    } else { $false }

                    $pushScript = Get-BashScript -ScriptName "Push-Shared.sh" -Placeholders @{
                        '__NAME__'         = $appName
                        '__REMOTE_ROOT__'  = $remoteRoot
                        '__SHARED_PATHS__' = ($sharedList -join ' ')
                        '__USE_SUDO__'     = ($(if ($useSudo) { '1' } else { '0' }))
                    }

                    $exitCode = Invoke-RemoteScript -ScriptContent $pushScript `
                                                    -User $user -IP $ip -Port $sshPort `
                                                    -KeyPath $privateKeyPath `
                                                    -ScriptPrefix "psdevops_push_shared_"
                    if ($exitCode -ne 0) { throw "Push-Shared.sh falló con código $exitCode." }

                    Write-Host ""
                    Write-Host "  Shared subido a $server ($ip): [$($sharedList -join ', ')]" -ForegroundColor Green
                    Write-Host ""

                    # Solo si se subió un .env (issue #84). Una llave RSA no deja nada pendiente
                    # —la app la lee del disco cuando la necesita— y avisar siempre convertiría
                    # esto en ruido, que es como el health check anterior dejó de leerse.
                    if ('.env' -in $sharedList) {
                        $procMgr = if ($deployConfig.runtime -and $deployConfig.runtime.processManager) {
                            [string]$deployConfig.runtime.processManager
                        } else { 'systemd' }
                        foreach ($linea in (New-SharedEnvRestartNotice -ProcessManager $procMgr `
                                                                       -AppName $appName -Server $server)) {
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
