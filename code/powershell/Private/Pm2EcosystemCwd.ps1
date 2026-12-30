# Pm2EcosystemCwd.ps1
# Cada app del ecosystem de pm2 que corre un release tiene que tener su cwd en 'current' (#148, #110).
#
# Sin él, pm2 resuelve el cwd contra el process.cwd() del CLI, que Node entrega ya resuelto
# (getcwd): la app queda registrada con releases/<release>, y un 'pm2 restart', un 'pm2 resurrect'
# o un cambio de 'current' siguen corriendo ese release, sin ninguna señal. Lo mismo con un script
# absoluto dentro de releases/: pm2 guarda pm_exec_path = path.resolve(cwd, script). Un aviso
# después de arrancar no bastó (nadie lo leía), así que el despliegue falla antes de mover 'current'.
#
# Dónde se revisa:
#   - aquí, para el plan y para -Apply antes de confirmar: el ecosystem generado desde publish.yaml
#     y un .json a mano, leídos como datos (ConvertFrom-Json acepta, como el objeto literal que
#     evalúa pm2, comentarios, comas finales, comillas simples y claves sin comillas; un BOM se
#     quita). Un .json que no se puede leer como datos (una expresión JavaScript) y un .cjs o .js
#     son código: correrlos en la máquina del operador ejecutaría código del proyecto durante un
#     plan, con otro directorio, otro entorno y otro node que los de pm2, y el veredicto podría
#     salir mal en los dos sentidos. El plan dice que los revisa el servidor.
#   - en el servidor, con la misma regla, en Install-NodeApi.sh antes de mover 'current', en
#     Manage-NodeProcess.sh antes de 'pm2 delete' y en ReleaseCheck-NodeApi.sh (plan y cambio de un
#     rollback): el bloque macss_ecosystem_cwd evalúa el archivo como pm2 un momento después (vm
#     para el .json, require desde la carpeta del release para .cjs/.js), así que no agrega
#     ejecución de código que no fuera a ocurrir igual.

function ConvertTo-PosixNormalizedPath {
    <#
    .SYNOPSIS
    Puro: una ruta absoluta POSIX normalizada como path.posix.normalize de node, sin '/' final.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($seg in ($Path -split '/')) {
        if ($seg -eq '' -or $seg -eq '.') { continue }
        if ($seg -eq '..') {
            if ($parts.Count -gt 0) { $parts.RemoveAt($parts.Count - 1) }
            continue
        }
        $parts.Add($seg)
    }
    return '/' + ($parts -join '/')
}

function Get-Pm2EcosystemCwdProblem {
    <#
    .SYNOPSIS
    Puro: las apps de un ecosystem JSON cuyo cwd no está en -Current o cuyo script está en releases/.
    .DESCRIPTION
    La misma regla que el bloque macss_ecosystem_cwd de los scripts del servidor:
      - cada app declara un cwd absoluto que, normalizado, es -Current o una carpeta dentro (un cwd
        relativo no sirve: pm2 lo resuelve contra el release físico, #110);
      - su script (o cmd, o command, los alias de pm2), resuelto contra ese cwd como lo hace pm2,
        no cae dentro de <app>/releases/. Un script con espacios pm2 lo corre con bash -c: no se
        resuelve.
    Las apps son 'apps' si existe, si no 'pm2', si no el documento (una app o una lista), como las
    lee pm2. Una app sin nombre se nombra por su script.

    Devuelve ParseError (vacío si se pudo leer como datos), Cannot (vacío salvo que pm2 no pudiera
    arrancarlo: una app sin script) y Bad: una entrada por app rechazada, con Name y Problem
    ('sin cwd', 'cwd "<valor>"' o 'script "<valor>" dentro de releases/').
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Json,
        [Parameter(Mandatory)][string]$Current
    )

    $cur = ConvertTo-PosixNormalizedPath $Current
    $releases = ConvertTo-PosixNormalizedPath "$(($cur -replace '/[^/]*$', ''))/releases"
    $inside = { param($p, $dir) $p -eq $dir -or $p.StartsWith("$dir/") }
    $result = { param($ParseError, $Cannot, $Bad) [pscustomobject]@{ ParseError = $ParseError; Cannot = $Cannot; Bad = @($Bad) } }

    # pm2 lee el .json con el BOM y lo evalúa igual (un U+FEFF inicial es espacio en JavaScript).
    # Si llegó leído como Latin-1, el BOM son tres caracteres.
    $text = $Json -replace '^(\uFEFF|\u00EF\u00BB\u00BF)+', ''
    try {
        $doc = $text | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return & $result "$($_.Exception.Message)" '' @()
    }
    # pm2 evalúa '(' + archivo + ')': un comentario // en la última línea, sin salto de línea
    # final, se come el ')' y pm2 no lo puede cargar. ConvertFrom-Json sí lo acepta.
    # Sin las cadenas ni los comentarios /* */, que pueden tener '//' (una URL).
    $bare = $text -replace '"(?:[^"\\\n]|\\.)*"', '""' -replace "'(?:[^'\\\n]|\\.)*'", "''" -replace '(?s)/\*.*?\*/', ''
    $last = ($bare -split '\n')[-1]
    if ($last -match '//') {
        return & $result '' 'termina en un comentario // sin salto de línea, y pm2 no podría evaluarlo (agregue un salto de línea al final)' @()
    }

    $prop = { param($o, $k) if ($null -ne $o -and $o -isnot [string] -and $o.PSObject.Properties[$k]) { $o.$k } else { $null } }
    $list = if ($doc -is [array]) { $doc }
            elseif (& $prop $doc 'apps') { & $prop $doc 'apps' }
            elseif (& $prop $doc 'pm2') { & $prop $doc 'pm2' }
            else { $doc }
    $apps = @(if ($null -eq $list) { @() } else { $list })

    $bad = [System.Collections.Generic.List[object]]::new()
    $i = 0
    foreach ($app in $apps) {
        $i++
        $scr = $null
        foreach ($k in 'script', 'cmd', 'command') {
            $v = & $prop $app $k
            if ($v) { $scr = "$v"; break }
        }
        $name = if ("$(& $prop $app 'name')") { "$(& $prop $app 'name')" }
                elseif ($scr) { [IO.Path]::GetFileNameWithoutExtension(($scr -split '/')[-1]) }
                else { "#$i" }
        if (-not $scr) {
            return & $result '' "la app $name no declara script, y pm2 no podría arrancarla" @()
        }
        $cwd = & $prop $app 'cwd'
        $n = if ($cwd -is [string] -and $cwd.StartsWith('/')) { ConvertTo-PosixNormalizedPath $cwd } else { '' }
        $problem = ''
        if (-not $n -or -not (& $inside $n $cur)) {
            $problem = if ($null -eq $cwd) { 'sin cwd' } else { "cwd $($cwd | ConvertTo-Json -Compress)" }
        } elseif ($scr -notmatch ' ') {
            $exec = if ($scr.StartsWith("/")) { ConvertTo-PosixNormalizedPath $scr } else { ConvertTo-PosixNormalizedPath "$n/$scr" }
            if (& $inside $exec $releases) { $problem = "script $($scr | ConvertTo-Json -Compress) dentro de releases/" }
        }
        if ($problem) { $bad.Add([pscustomobject]@{ Name = $name; Problem = $problem }) }
    }
    return & $result '' '' $bad
}

function Get-GitHeadFileText {
    <#
    .SYNOPSIS
    El contenido de un archivo en HEAD, tal cual: como UTF-8 y con el salto de línea final.
    .DESCRIPTION
    Con '& git show', PowerShell parte la salida en líneas (pierde si el archivo termina en un
    salto de línea) y la decodifica con [Console]::OutputEncoding, que cambiarlo puede fallar sin
    consola en Windows PowerShell 5.1. Leer el proceso directamente evita las dos cosas. Se
    prueba también desde un job (sin consola).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)][string]$Path
    )

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = (Get-Command git -CommandType Application | Select-Object -First 1).Source
    # Una \ final escaparía la comilla de cierre ("C:\"): se quita, y una raíz queda como C:\.
    $root = $ProjectRoot.TrimEnd('\')
    if ($root -eq '' -or $root -match '^[A-Za-z]:$') { $root = "$root\." }
    $psi.Arguments = "-C `"$root`" show `"HEAD:./$Path`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    # Sin esto git hereda la entrada estándar, y en un proceso sin consola (un job) no termina.
    $psi.RedirectStandardInput = $true
    $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $proc = [System.Diagnostics.Process]::Start($psi)
    try {
        $proc.StandardInput.Close()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $text = $proc.StandardOutput.ReadToEnd()
        $proc.WaitForExit()
        $null = $errTask.Result
        if ($proc.ExitCode -ne 0) { throw "git show HEAD:./$Path terminó con código $($proc.ExitCode)" }
        return $text
    } finally { $proc.Dispose() }
}

function Get-NodeApiEcosystemCheck {
    <#
    .SYNOPSIS
    El ecosystem que va a usar pm2 en el release, revisado antes de armar o subir nada.
    .DESCRIPTION
    Devuelve Level y Text:
      none   systemd, o pm2 sin ecosystem (camino directo: pm2 start --cwd current)
      ok     el ecosystem generado desde publish.yaml, o un .json de HEAD, con cada cwd en current
      info   un .cjs o .js de HEAD, o un .json que no se puede leer como datos: es código y no se
             ejecuta aquí; lo revisa el servidor
      error  una app sin cwd en current o con el script en releases/, una app sin script o un
             ecosystem que no se puede generar; Text nombra las apps y las dos correcciones

    Es el mismo orden que en el servidor: el generado (runtime.env o runtime.processes, que
    Install-NodeApi.sh copia como ecosystem.config.json), y si no, el primero de HEAD entre
    ecosystem.config.json, .cjs y .js. Se lee de HEAD porque el artefacto sale de HEAD (ADR 0031):
    un archivo sin commitear no viaja.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ProjectRoot,
        [Parameter(Mandatory)]$PublishConfig,
        [Parameter(Mandatory)][string]$ProcessManager,
        [Parameter(Mandatory)][string]$AppName,
        [Parameter(Mandatory)][string]$Entrypoint,
        [Parameter(Mandatory)][string]$Current
    )

    $result = { param($Level, $Text) [pscustomobject]@{ Level = $Level; Text = $Text } }
    if ($ProcessManager -ne 'pm2') { return & $result 'none' '' }

    $fix = "Declare cwd: '$Current' (o una carpeta dentro de current) en cada app, con su script dentro de " +
           "current o relativo a él, o declare runtime.processes en publish.yaml: el ecosystem.config.json " +
           "que genera el módulo ya lo declara."
    $serverChecks = "-Apply lo evalúa en el servidor, como pm2, antes de mover current, y no despliega si una app " +
                    "no declara un cwd dentro de $Current."
    $verdict = {
        param($File, $Json)
        $p = Get-Pm2EcosystemCwdProblem -Json $Json -Current $Current
        if ($p.ParseError) {
            return & $result 'info' "$File no se puede leer como datos (pm2 lo evalúa como una expresión JavaScript): $serverChecks"
        }
        if ($p.Cannot) { return & $result 'error' "${File}: $($p.Cannot)." }
        if (@($p.Bad).Count -eq 0) { return & $result 'ok' "$File, cada app con cwd en $Current" }
        $apps = @($p.Bad | ForEach-Object { "$($_.Name) ($($_.Problem))" }) -join ', '
        return & $result 'error' ("$File no declara un cwd dentro de $Current, o tiene el script en releases/, en: $apps. " +
            "Así pm2 registra el release físico, y un 'pm2 restart' o un rollback siguen corriendo ese release (#110). $fix")
    }

    $runtime = if ($PublishConfig -is [System.Collections.IDictionary]) { $PublishConfig['runtime'] } else { $PublishConfig.runtime }
    $get = { param($k) if ($null -eq $runtime) { $null } elseif ($runtime -is [System.Collections.IDictionary]) { $runtime[$k] } else { $runtime.$k } }
    $rtEnv = & $get 'env'
    $rtProcs = & $get 'processes'
    if ($rtEnv -or $rtProcs) {
        # Lo mismo que genera -Apply (paso 7b): el restart no cambia el cwd, se usan los defaults.
        try {
            $json = New-Pm2EcosystemJson -AppName $AppName -Entrypoint $Entrypoint -RuntimeEnv $rtEnv `
                -Processes $rtProcs -WorkingDir $Current
        } catch {
            return & $result 'error' "no se puede generar el ecosystem desde publish.yaml: $($_.Exception.Message)"
        }
        return & $verdict 'ecosystem.config.json (generado desde publish.yaml)' $json
    }

    foreach ($f in 'ecosystem.config.json', 'ecosystem.config.cjs', 'ecosystem.config.js') {
        & git -C $ProjectRoot cat-file -e "HEAD:./$f" *> $null
        if ($LASTEXITCODE -ne 0) { continue }
        if ($f -like '*.json') {
            return & $verdict $f (Get-GitHeadFileText -ProjectRoot $ProjectRoot -Path $f)
        }
        return & $result 'info' "$f es código y no se ejecuta aquí: $serverChecks"
    }
    return & $result 'none' ''
}
