# DartBuildHelpers.ps1
# Helpers de Invoke-DartBuild (ADR 0029): un CLI Dart compilado con `dart compile exe`, un binario
# por ambiente. El env file se lee con Get-FlutterBuildEnv y el contrato con
# Test-FlutterEnvContract (ADR 0018): la regla de que llega al binario es la misma.
#
#   Resolve-DartBinaryName        — nombre del binario: -Name, clave *_BINARY_NAME o el pubspec.
#   Resolve-DartEntrypoint        — que archivo de bin/ se compila.
#   ConvertTo-DartDefineArguments — los defines como -DCLAVE=valor, rechazando comas.
#   Get-DartHostOs                — sistema del equipo, en los nombres de --target-os.
#   Get-DartBinaryFileName        — nombre del archivo: .exe solo en Windows.
#   Test-DartBinaryFormat         — el binario es del sistema pedido (PE o ELF).

# La clave del env file que nombra el binario. Sufijo y no nombre fijo: cada CLI conserva su
# prefijo (MA_BINARY_NAME, SKILLWIRE_BINARY_NAME) y la misma clave llega al binario como define,
# asi que el CLI sabe con que nombre fue instalado (ayuda, mensajes de uso).
$script:DartBinaryNameKeyPattern = '^([A-Za-z0-9]+_)*BINARY_NAME$'

function Resolve-DartBinaryName {
    <#
    .SYNOPSIS
        Nombre del binario (sin extension): -Name, la clave *_BINARY_NAME del env file o el name
        del pubspec, en ese orden.
    .DESCRIPTION
        Falla en vez de adivinar:
          - dos claves *_BINARY_NAME: no hay forma de saber cual vale;
          - la clave declarada pero vacia: caer al name del pubspec daria a uat el nombre de
            produccion y un binario reemplazaria al otro al instalarlo;
          - -Name distinto de la clave: el archivo se llamaria distinto de lo que el binario cree
            ser, porque la clave tambien llega como define.
        El nombre solo admite letras, digitos, punto, guion y guion bajo, sin .exe.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        $BuildEnv,
        [string]$Name,
        [Parameter(Mandatory)][string]$PackageName
    )

    $fromEnv = $null
    if ($BuildEnv) {
        $keys = @($BuildEnv.Defines.Keys | Where-Object { $_ -match $script:DartBinaryNameKeyPattern })
        if ($keys.Count -gt 1) {
            throw "El env file declara varias claves de nombre de binario ($($keys -join ', ')). Deje una sola."
        }
        if ($keys.Count -eq 1) {
            $fromEnv = "$($BuildEnv.Defines[$keys[0]])".Trim()
            if (-not $fromEnv) {
                throw "La clave $($keys[0]) esta vacia en $(Split-Path -Leaf $BuildEnv.Path). Dele el nombre del binario o quitela."
            }
            if ($Name -and $Name -ne $fromEnv) {
                throw "$($keys[0])='$fromEnv' en el env file y -Name '$Name' no coinciden. " +
                      "La clave llega al binario como define: use una sola fuente."
            }
        }
    }

    $result = if ($Name) { $Name } elseif ($fromEnv) { $fromEnv } else { $PackageName }

    if ($result -match '(?i)\.exe$') {
        throw "El nombre del binario '$result' no debe llevar .exe: el cmdlet la agrega si el destino es Windows."
    }
    if ($result -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        throw "El nombre del binario '$result' no es valido: solo letras, digitos, '.', '-' y '_', empezando por letra o digito."
    }
    return $result
}

function Resolve-DartEntrypoint {
    <#
    .SYNOPSIS
        Archivo que se compila, relativo al proyecto y con barras normales.
    .DESCRIPTION
        -Target si se da (tiene que existir). Si no, bin/<paquete>.dart, el que usa `dart run`; si
        no existe y bin/ tiene un solo .dart, ese, como `dart build cli`. Con varios, falla
        listandolos: elegir uno al azar compilaria otra herramienta.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$PackageName,
        [string]$Target
    )

    if ($Target) {
        $rel = $Target -replace '\\', '/'
        if (-not (Test-Path -LiteralPath (Join-Path $ProjectRoot $rel) -PathType Leaf)) {
            throw "El entrypoint '$rel' no existe en $ProjectRoot."
        }
        return $rel
    }

    if (Test-Path -LiteralPath (Join-Path $ProjectRoot "bin/$PackageName.dart") -PathType Leaf) {
        return "bin/$PackageName.dart"
    }

    $found = @(Get-ChildItem -LiteralPath (Join-Path $ProjectRoot 'bin') -Filter '*.dart' -File -ErrorAction SilentlyContinue |
               Sort-Object Name | ForEach-Object Name)
    if ($found.Count -eq 1) { return "bin/$($found[0])" }
    if ($found.Count -eq 0) {
        throw "No hay bin/$PackageName.dart ni otro .dart en bin/ de $ProjectRoot. Indique el entrypoint con -Target."
    }
    throw "bin/ tiene varios entrypoints ($($found -join ', ')) y ninguno es bin/$PackageName.dart. Elija uno con -Target."
}

function ConvertTo-DartDefineArguments {
    <#
    .SYNOPSIS
        Los defines como argumentos -DCLAVE=valor de `dart compile exe`.
    .DESCRIPTION
        `dart compile exe` no tiene --define-from-file: cada define va en la linea de ordenes.
        Y separa varias declaraciones con comas dentro de un mismo -D: `-DX=a,b` compila X='a'
        sin error (probado con Dart 3.11.5). Un valor con coma se rechaza en vez de llegar
        truncado. El error nombra la clave, nunca el valor.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][System.Collections.IDictionary]$Defines
    )

    $withComma = @($Defines.Keys | Where-Object { "$($Defines[$_])".Contains(',') })
    if ($withComma.Count) {
        throw "El valor de $($withComma -join ', ') tiene una coma: dart compile exe parte -D en las comas " +
              "y el binario recibiria el valor truncado. Quite la coma del valor."
    }
    return [string[]]@($Defines.Keys | ForEach-Object { "-D$_=$($Defines[$_])" })
}

function Get-DartHostOs {
    <#
    .SYNOPSIS
        Sistema del equipo con los nombres de --target-os: windows, linux o macos.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ($IsWindows -or $env:OS -eq 'Windows_NT') { return 'windows' }
    if ($IsMacOS) { return 'macos' }
    return 'linux'
}

function Get-DartBinaryFileName {
    <#
    .SYNOPSIS
        Nombre del archivo del binario: con .exe solo si el destino es Windows.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$TargetOs
    )

    if ($TargetOs -eq 'windows') { return "$Name.exe" }
    return $Name
}

function Test-DartBinaryFormat {
    <#
    .SYNOPSIS
        Indica si el archivo es un ejecutable del sistema pedido: PE ('MZ') en Windows, ELF en Linux.
    .DESCRIPTION
        Para macOS solo comprueba que el archivo exista: dart no compila de forma cruzada hacia
        macOS, asi que ese binario solo sale en un Mac.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$TargetOs
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    switch ($TargetOs) {
        'linux' { return (Test-ElfBinary -Path $Path) }
        'windows' {
            $stream = [System.IO.File]::OpenRead($Path)
            try {
                $head = New-Object byte[] 2
                $read = $stream.Read($head, 0, 2)
            } finally { $stream.Dispose() }
            return ($read -eq 2 -and $head[0] -eq 0x4D -and $head[1] -eq 0x5A)
        }
        default { return $true }
    }
}
