# RemoteScriptCapture.Tests.ps1
# Invoke-RemoteScriptCapture devuelve lo que dijo un sondeo. Con -WithExitCode devuelve también el
# código de ssh: el de su script, o 255 si ssh no pudo conectar o se cortó. Sin él, un sondeo que
# falló solo se nota si su salida no se puede interpretar. Los que no lo piden reciben las líneas,
# como siempre.
#
# ssh y scp se simulan con funciones (le ganan al programa): ningún servidor de por medio.

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"

    function scp { $global:LASTEXITCODE = 0 }
    function ssh { foreach ($l in $script:sshSays) { $l }; $global:LASTEXITCODE = $script:sshCode }

    $script:target = @{ ScriptContent = 'echo hola'; User = 'deploy'; IP = '192.0.2.10'; Port = 22; KeyPath = 'k' }
}

Describe 'Invoke-RemoteScriptCapture' {
    BeforeEach {
        $script:sshSays = @('A:1', 'B:2')
        $script:sshCode = 0
    }

    It 'sin -WithExitCode devuelve solo las líneas, como siempre, aunque el script haya fallado' {
        foreach ($code in 0, 3, 255) {
            $script:sshCode = $code
            $out = Invoke-RemoteScriptCapture @script:target
            @($out) | Should -Be @('A:1', 'B:2')
        }
    }

    It '-WithExitCode devuelve las líneas y el código de ssh' {
        $script:sshCode = 3
        $r = Invoke-RemoteScriptCapture @script:target -WithExitCode
        @($r.Lines) | Should -Be @('A:1', 'B:2')
        $r.ExitCode | Should -Be 3
    }

    It '-WithExitCode con ssh que no conecta: 255 y lo que dijo ssh' {
        $script:sshSays = @('ssh: connect to host 192.0.2.10 port 22: Connection refused')
        $script:sshCode = 255
        $r = Invoke-RemoteScriptCapture @script:target -WithExitCode
        $r.ExitCode | Should -Be 255
        @($r.Lines).Count | Should -Be 1
    }

    It '-WithExitCode sin salida: Lines vacío (no $null) y el código' {
        $script:sshSays = @()
        $r = Invoke-RemoteScriptCapture @script:target -WithExitCode
        $r.ExitCode | Should -Be 0
        $r.Lines.GetType().IsArray | Should -BeTrue
        $r.Lines.Count | Should -Be 0
    }
}
