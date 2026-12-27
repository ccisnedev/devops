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
        leer las pistas abre una edición y la descarta.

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
    throw 'Publish-AppGoogle todavía no está implementado.'
}
