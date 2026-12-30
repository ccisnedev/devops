# PublishNodeApiNodeMajor.Tests.ps1
# ADR 0031: el major de Node del entorno de build tiene que ser el del servidor.
#
# npm ci compila los módulos nativos (*.node) en el entorno de build (WSL en Windows, el equipo en
# Linux), con build:true y con build:false (los dos corren npm ci --omit=dev ahí). Un módulo
# nativo que no sea N-API queda atado al ABI del major de Node con que se compiló: compilado con
# Node 22 no carga con Node 20. El despliegue terminaba en verde y la app fallaba al arrancar.
#
# El plan y el apply leen `node -v` de los dos lados; si los majors difieren, bloquean y dicen
# qué instalar dónde. Si no se puede leer alguno de los dos, bloquean: no se supone. No hay
# opt-out, y no se mira el node de los procesos que arrancan: eso lo tiene que detectar el
# /health de la app.

BeforeDiscovery {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"

    $script:hasWslBuilder = $false
    if ($env:OS -eq 'Windows_NT' -and $env:GITHUB_ACTIONS -ne 'true' -and (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
        try {
            $d = Get-ValidWSLDistro 6>$null
            & wsl.exe -d $d -- bash -c 'command -v node >/dev/null && command -v npm >/dev/null' 2>$null | Out-Null
            $script:hasWslBuilder = ($LASTEXITCODE -eq 0)
        } catch { $script:hasWslBuilder = $false }
    }
}

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"
    . "$PSScriptRoot/../Private/ConvertTo-WSLPath.ps1"
    . "$PSScriptRoot/../Private/NodeApiBuild.ps1"
    $script:Cmdlet = Get-Content "$PSScriptRoot/../Functions/Publish-NodeApi.ps1" -Raw

    # El bloque de un parameter set del cmdlet, para no confundir lo que hace -Plan con -Apply.
    function Get-CmdletBlock([string]$Name, [string]$Next) {
        $i = $script:Cmdlet.IndexOf("'$Name' {")
        $j = $script:Cmdlet.IndexOf("'$Next' {", $i + 1)
        $i | Should -BeGreaterThan 0
        $j | Should -BeGreaterThan $i
        return $script:Cmdlet.Substring($i, $j - $i)
    }

    function V([string]$Text) { ConvertFrom-NodeVersionOutput -Lines @("NODE:$Text") }
}

Describe "ConvertFrom-NodeVersionOutput — la línea NODE: del sondeo" {

    It "lee la versión y el major" {
        $v = ConvertFrom-NodeVersionOutput -Lines @('CURRENT:none', 'NODE:v22.24.0', 'SERVICE:online')
        $v.Version | Should -Be '22.24.0'
        $v.Major | Should -Be 22
    }

    It "sin node en el PATH, no hay versión" {
        ConvertFrom-NodeVersionOutput -Lines @('NODE:none') | Should -BeNullOrEmpty
    }

    It "sin la línea, o con basura, no hay versión (no se supone)" {
        ConvertFrom-NodeVersionOutput -Lines @('CURRENT:none') | Should -BeNullOrEmpty
        ConvertFrom-NodeVersionOutput -Lines @('NODE:command not found') | Should -BeNullOrEmpty
        ConvertFrom-NodeVersionOutput -Lines @() | Should -BeNullOrEmpty
    }
}

Describe "New-NodeVersionProbeScript — cómo se busca node" {

    It "en el servidor, como el despliegue: nvm si existe, luego el PATH" {
        $deploy = Get-Content "$PSScriptRoot/../Private/scripts/Manage-NodeProcess.sh" -Raw
        $s = New-NodeVersionProbeScript -LoadNvm
        foreach ($t in 'export NVM_DIR="$HOME/.nvm"', '[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"') {
            $deploy | Should -Match ([regex]::Escape($t))
            $s | Should -Match ([regex]::Escape($t))
        }
        $s | Should -Match 'command -v node'
        $s | Should -Match 'NODE:none'
    }

    It "no cae en silencio a /usr/bin/node como hace Manage-NodeProcess.sh" {
        New-NodeVersionProbeScript -LoadNvm | Should -Not -Match '/usr/bin/node'
    }

    It "en el entorno de build, como el script de build: el PATH, sin nvm" {
        $build = Get-Content "$PSScriptRoot/../Private/scripts/Build-NodeApiPackage.sh" -Raw
        $build | Should -Not -Match 'nvm\.sh'
        New-NodeVersionProbeScript | Should -Not -Match 'nvm'
    }
}

Describe "Get-NodeApiNodeMajorCheck — el mismo major de los dos lados" {

    It "mismo major: ok, y muestra las dos versiones" {
        $c = Get-NodeApiNodeMajorCheck -BuildNode (V 'v22.24.0') -ServerNode (V 'v22.11.0') `
                -BuildWhere 'WSL (Ubuntu)' -Server 'prod' -User 'deploy'
        $c.Level | Should -Be 'ok'
        $c.Versions | Should -Match '22\.24\.0'
        $c.Versions | Should -Match '22\.11\.0'
        $c.Versions | Should -Match 'WSL \(Ubuntu\)'
    }

    It "majors distintos: bloquea y dice qué major instalar dónde" {
        $c = Get-NodeApiNodeMajorCheck -BuildNode (V 'v22.24.0') -ServerNode (V 'v20.19.4') `
                -BuildWhere 'WSL (Ubuntu)' -Server 'prod' -User 'deploy'
        $c.Level | Should -Be 'error'
        $c.Text | Should -Match 'Instale Node 20 en WSL \(Ubuntu\)'
        $c.Text | Should -Match 'Node 22 en el servidor prod'
        $c.Text | Should -Not -Match 'allowNodeMajorMismatch'
        $c.Versions | Should -Match '20\.19\.4'
    }

    It "no hay opt-out: sin parámetro para aceptar majors distintos, y solo ok o error" {
        (Get-Command Get-NodeApiNodeMajorCheck).Parameters.Keys | Should -Not -Contain 'AllowMismatch'
        Get-Command Get-NodeApiAllowNodeMajorMismatch -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        $c = Get-NodeApiNodeMajorCheck -BuildNode (V 'v22.1.0') -ServerNode (V 'v22.2.0') -BuildWhere 'x' -Server 's' -User 'u'
        @($c.PSObject.Properties.Name | Sort-Object) | Should -Be @('Level', 'Text', 'Versions')
    }

    It "sin la versión del servidor: bloquea" {
        $c = Get-NodeApiNodeMajorCheck -BuildNode (V 'v22.24.0') -ServerNode $null `
                -BuildWhere 'WSL (Ubuntu)' -Server 'prod' -User 'deploy'
        $c.Level | Should -Be 'error'
        $c.Text | Should -Match 'servidor prod'
        $c.Text | Should -Match 'deploy'
        $c.Text | Should -Match 'nvm'
        $c.Versions | Should -Match 'desconocid'
    }

    It "sin node en el entorno de build: bloquea y dice qué instalar ahí" {
        $c = Get-NodeApiNodeMajorCheck -BuildNode $null -ServerNode (V 'v20.19.4') `
                -BuildWhere 'WSL (Ubuntu)' -Server 'prod' -User 'deploy'
        $c.Level | Should -Be 'error'
        $c.Text | Should -Match 'Instale Node 20 en WSL \(Ubuntu\)'
    }

}

Describe "Publish-NodeApi — cableado del chequeo de Node" {

    BeforeAll {
        $script:Plan = Get-CmdletBlock 'Plan' 'PushShared'
        $script:Apply = Get-CmdletBlock 'Apply' 'Plan'
    }

    It "-Plan lee node del servidor en el mismo sondeo, y node del entorno de build" {
        $script:Plan | Should -Match 'New-NodeVersionProbeScript -LoadNvm'
        $script:Plan | Should -Match 'Get-NodeApiBuildNodeVersion'
        $script:Plan | Should -Match 'Get-NodeApiNodeMajorCheck'
        $script:Plan | Should -Match 'Node:'
    }

    It "-Apply lo vuelve a leer (el plan puede estar viejo) y lo muestra en el resumen" {
        $script:Apply | Should -Match "Invoke-RemoteScriptCapture[^\r\n]*New-NodeVersionProbeScript -LoadNvm|New-NodeVersionProbeScript -LoadNvm[\s\S]{0,400}psdevops_nodever_"
        $script:Apply | Should -Match 'Get-NodeApiBuildNodeVersion'
        $script:Apply | Should -Match 'Get-NodeApiNodeMajorCheck'
        $script:Apply | Should -Match 'Node:'
    }

    It "-Apply bloquea antes de confirmar, compilar o subir nada" {
        $iCheck = $script:Apply.IndexOf('$nodeCheck.Level -eq ''error''')
        $iCheck | Should -BeGreaterThan 0
        $iCheck | Should -BeLessThan $script:Apply.IndexOf('Confirm-MacssChange')
        $iCheck | Should -BeLessThan $script:Apply.IndexOf('Invoke-NodeApiLinuxBuild')
        $iCheck | Should -BeLessThan $script:Apply.IndexOf('Invoke-RemoteCopy')
    }

    It "-Apply no pasa un major al build, no lo registra en el RELEASE ni sondea los procesos después de arrancar" {
        $script:Apply | Should -Not -Match 'ExpectedNodeMajor|__NODE_MAJOR__|Test-NodeProcessNodeMajor|psdevops_procs_nodeapi_'
        Get-Content "$PSScriptRoot/../Private/scripts/Install-NodeApi.sh" -Raw | Should -Not -Match 'node_major'
        Get-Content "$PSScriptRoot/../Private/scripts/ReleaseCheck-NodeApi.sh" -Raw | Should -Not -Match 'node_major'
        Get-Content "$PSScriptRoot/../Private/scripts/Test-NodeProcessRelease.sh" -Raw | Should -Not -Match 'node_of_pid'
        Get-Content "$PSScriptRoot/../Private/scripts/Build-NodeApiPackage.sh" -Raw | Should -Not -Match 'EXPECT_NODE_MAJOR'
    }

    It "el módulo no lee runtime.allowNodeMajorMismatch" {
        $code = Get-ChildItem "$PSScriptRoot/../Functions", "$PSScriptRoot/../Private" -Recurse -File | Get-Content -Raw
        ($code -join "`n") | Should -Not -Match 'allowNodeMajorMismatch'
    }
}

Describe "En WSL: la versión de node del build y la verificación en el script" -Skip:(-not $script:hasWslBuilder) {

    BeforeAll {
        $script:distro = Get-ValidWSLDistro 6>$null
        $script:wslMajor = [int](((& wsl.exe -d $script:distro -- bash -c 'node -v') -replace '^v', '') -split '\.')[0]
    }

    It "Get-NodeApiBuildNodeVersion lee el node que usa el build" {
        $v = Get-NodeApiBuildNodeVersion -Strategy wsl -Distro $script:distro
        $v.Major | Should -Be $script:wslMajor
    }

    It "el sondeo del servidor carga nvm: un node de nvm gana al del PATH (HOME de prueba, sin tocar el sistema)" {
        # nvm.sh falso que antepone un node falso al PATH: es lo que hace nvm con la versión por defecto.
        $setup = @'
set -e
H=$(mktemp -d)
mkdir -p "$H/.nvm" "$H/fake/bin"
printf '#!/bin/sh\necho v20.0.0\n' > "$H/fake/bin/node"
chmod +x "$H/fake/bin/node"
printf 'export PATH="%s/fake/bin:$PATH"\n' "$H" > "$H/.nvm/nvm.sh"
echo "$H"
'@
        $f = Join-Path ([IO.Path]::GetTempPath()) "d189-nvm-$([guid]::NewGuid().ToString('N').Substring(0,8)).sh"
        $p = Join-Path ([IO.Path]::GetTempPath()) "d189-probe-$([guid]::NewGuid().ToString('N').Substring(0,8)).sh"
        try {
            [IO.File]::WriteAllText($f, ($setup -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
            [IO.File]::WriteAllText($p, ((New-NodeVersionProbeScript -LoadNvm) -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
            $h = (& wsl.exe -d $script:distro -- bash (ConvertTo-WSLPath -winPath $f -WSLDistro $script:distro)).Trim()
            try {
                $out = & wsl.exe -d $script:distro -- env "HOME=$h" bash (ConvertTo-WSLPath -winPath $p -WSLDistro $script:distro)
                (ConvertFrom-NodeVersionOutput -Lines @($out)).Major | Should -Be 20
                $outNoNvm = & wsl.exe -d $script:distro -- bash (ConvertTo-WSLPath -winPath $p -WSLDistro $script:distro)
                (ConvertFrom-NodeVersionOutput -Lines @($outNoNvm)).Major | Should -Be $script:wslMajor
            } finally {
                & wsl.exe -d $script:distro -- rm -rf $h
            }
        } finally { Remove-Item -LiteralPath $f, $p -ErrorAction SilentlyContinue }
    }
}
