function Copy-MacssScaffold {
    <#
    .SYNOPSIS
        Copia al directorio actual las plantillas de un cmdlet (acción -Init, ADR 0002).
    .DESCRIPTION
        No sobrescribe: un archivo que ya existe se deja como está y se informa. No hace
        ninguna acción remota. Las rutas son relativas a Resources/<Cmdlet>/templates y se
        reproducen tal cual en el destino (por ejemplo deploy/service.yaml).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Cmdlet,
        [Parameter(Mandatory)][string[]]$Files,
        [string]$Destination = (Get-Location).Path
    )

    $root = Join-Path $PSScriptRoot "..\Resources\$Cmdlet\templates"
    foreach ($file in $Files) {
        $source = Join-Path $root $file
        if (-not (Test-Path -LiteralPath $source)) { throw "Plantilla no encontrada: $source" }

        $target = Join-Path $Destination $file
        if (Test-Path -LiteralPath $target) {
            Write-Host "  Existe: $file (no se modificó)" -ForegroundColor Yellow
            continue
        }
        $folder = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $folder)) { $null = New-Item -ItemType Directory -Path $folder -Force }
        Copy-Item -LiteralPath $source -Destination $target
        Write-Host "  Creado: $file" -ForegroundColor Green
    }
}
