# DeployUserHelpers.Tests.ps1
# New-DeployUser (ADR 0024): destino derivado del alias del administrador, estado local
# (llave y alias), lectura del sondeo y plan. Sin servidor: la creación real de la cuenta se
# prueba en NewDeployUser.container.test.ps1.

BeforeAll {
    . "$PSScriptRoot/../Private/Read-SSHConfig.ps1"
    . "$PSScriptRoot/../Private/SshHelpers.ps1"
    . "$PSScriptRoot/../Private/DeployPlan.ps1"
    . "$PSScriptRoot/../Private/DeployUserHelpers.ps1"

    function New-SshDir {
        param([string]$Config)
        $dir = Join-Path ([IO.Path]::GetTempPath()) "deployuser-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        New-Item -ItemType Directory -Path $dir | Out-Null
        $cfg = Join-Path $dir 'config'
        Set-Content -Path $cfg -Value $Config
        return $cfg
    }

    $script:AdminBlock = @(
        'Host web'
        '    HostName 192.0.2.10'
        '    User admin'
        '    Port 2222'
        '    IdentityFile ~/.ssh/web'
    ) -join "`n"

    function New-Probe {
        param([hashtable]$Values = @{})
        $v = @{ ADMIN = 'admin'; ADMINSUDO = 'nopasswd'; USER = 'missing' }
        foreach ($k in $Values.Keys) { $v[$k] = $Values[$k] }
        return ConvertFrom-DeployUserProbe -Lines @($v.Keys | ForEach-Object { "$($_):$($v[$_])" })
    }

    function Get-Row($Plan, $Section, $Label) { ConvertTo-DeployPlanRow $Plan.Sections[$Section][$Label] }
}

Describe "Resolve-DeployUserTarget" {
    It "deriva el alias <vm>-<usuario>, la llave y el destino del alias del administrador" {
        $cfg = New-SshDir $script:AdminBlock
        $t = Resolve-DeployUserTarget -Server web -User deploy -ConfigPath $cfg
        $t.DeployAlias | Should -Be 'web-deploy'
        $t.HostName | Should -Be '192.0.2.10'
        $t.Port | Should -Be 2222
        $t.AdminUser | Should -Be 'admin'
        $t.KeyPath | Should -Be (Join-Path (Split-Path -Parent $cfg) 'web-deploy')
    }

    It "acepta otro nombre con -User" {
        $cfg = New-SshDir $script:AdminBlock
        (Resolve-DeployUserTarget -Server web -User svc-web -ConfigPath $cfg).DeployAlias | Should -Be 'web-svc-web'
    }

    It "rechaza un nombre de usuario inválido" {
        $cfg = New-SshDir $script:AdminBlock
        { Resolve-DeployUserTarget -Server web -User 'Deploy User' -ConfigPath $cfg } | Should -Throw '*no es un nombre de usuario Linux válido*'
    }

    It "rechaza un alias que ya entra como la cuenta de despliegue" {
        $cfg = New-SshDir ($script:AdminBlock -replace 'User admin', 'User deploy')
        { Resolve-DeployUserTarget -Server web -User deploy -ConfigPath $cfg } | Should -Throw '*alias del administrador*'
    }

    It "falla si el alias del administrador no existe" {
        $cfg = New-SshDir $script:AdminBlock
        { Resolve-DeployUserTarget -Server otro -User deploy -ConfigPath $cfg } | Should -Throw '*otro*'
    }
}

Describe "Get-DeployUserLocalState" {
    It "sin llave ni alias: ambos faltan" {
        $cfg = New-SshDir $script:AdminBlock
        $s = Get-DeployUserLocalState -Target (Resolve-DeployUserTarget -Server web -User deploy -ConfigPath $cfg)
        $s.KeyState | Should -Be 'missing'
        $s.KeyBlob | Should -Be ''
        $s.AliasState | Should -Be 'missing'
    }

    It "llave presente: devuelve su blob" {
        $cfg = New-SshDir $script:AdminBlock
        $t = Resolve-DeployUserTarget -Server web -User deploy -ConfigPath $cfg
        Set-Content -Path $t.KeyPath -Value 'PRIVATE'
        Set-Content -Path "$($t.KeyPath).pub" -Value 'ssh-ed25519 AAAAblob deploy@web'
        $s = Get-DeployUserLocalState -Target $t
        $s.KeyState | Should -Be 'present'
        $s.KeyBlob | Should -Be 'AAAAblob'
    }

    It "llave privada sin .pub: rota" {
        $cfg = New-SshDir $script:AdminBlock
        $t = Resolve-DeployUserTarget -Server web -User deploy -ConfigPath $cfg
        Set-Content -Path $t.KeyPath -Value 'PRIVATE'
        (Get-DeployUserLocalState -Target $t).KeyState | Should -Be 'broken'
    }

    It "alias existente con los mismos datos: coincide" {
        $cfg = New-SshDir $script:AdminBlock
        $t = Resolve-DeployUserTarget -Server web -User deploy -ConfigPath $cfg
        Add-Content -Path $cfg -Value ("`n" + (New-SshConfigEntry -Alias web-deploy -HostName 192.0.2.10 -User deploy -Port 2222 -IdentityFile $t.KeyPath))
        (Get-DeployUserLocalState -Target $t).AliasState | Should -Be 'match'
    }

    It "alias existente con otro servidor: no coincide y dice qué difiere" {
        $cfg = New-SshDir $script:AdminBlock
        $t = Resolve-DeployUserTarget -Server web -User deploy -ConfigPath $cfg
        Add-Content -Path $cfg -Value ("`n" + (New-SshConfigEntry -Alias web-deploy -HostName 192.0.2.99 -User deploy -Port 2222 -IdentityFile $t.KeyPath))
        $s = Get-DeployUserLocalState -Target $t
        $s.AliasState | Should -Be 'mismatch'
        $s.AliasDetail | Should -Match '192.0.2.99'
    }
}

Describe "ConvertFrom-DeployUserProbe" {
    It "lee las líneas del sondeo" {
        $p = ConvertFrom-DeployUserProbe -Lines @('ADMIN:admin', 'ADMINSUDO:password', 'USER:exists', 'HOME:/home/deploy',
            'SHELL:/bin/bash', 'GROUPS:deploy docker', 'PRIVGROUPS:docker', 'SUDOERS:unknown', 'AUTHKEY:unknown', 'ruido')
        $p.Reached | Should -BeTrue
        $p.AdminSudo | Should -Be 'password'
        $p.PrivGroups | Should -Be @('docker')
        $p.Home | Should -Be '/home/deploy'
    }

    It "sin salida: no se llegó al servidor" {
        (ConvertFrom-DeployUserProbe -Lines @('ssh: connect to host 192.0.2.10 port 2222: Connection refused')).Reached | Should -BeFalse
    }
}

Describe "ConvertTo-DeployUserPlan" {
    BeforeEach {
        $cfg = New-SshDir $script:AdminBlock
        $script:t = Resolve-DeployUserTarget -Server web -User deploy -ConfigPath $cfg
        $script:missingLocal = [pscustomobject]@{ KeyState = 'missing'; KeyBlob = ''; AliasState = 'missing'; AliasDetail = '' }
    }

    It "servidor y equipo limpios: sin bloqueantes y con todas las acciones" {
        $plan = ConvertTo-DeployUserPlan -Target $t -Local $missingLocal -Probe (New-Probe)
        @(Get-DeployPlanBlocker -Plan $plan).Count | Should -Be 0
        $plan.Actions[0] | Should -Match 'Generar la llave'
        ($plan.Actions -join "`n") | Should -Match "Crear la cuenta 'deploy'"
        ($plan.Actions -join "`n") | Should -Match 'authorized_keys'
        ($plan.Actions -join "`n") | Should -Match "Host web-deploy"
        $plan.Actions[-1] | Should -Match 'no puede usar sudo'
    }

    It "todo listo: solo queda la verificación" {
        $local = [pscustomobject]@{ KeyState = 'present'; KeyBlob = 'AAAA'; AliasState = 'match'; AliasDetail = '' }
        $probe = New-Probe @{ USER = 'exists'; HOME = '/home/deploy'; SHELL = '/bin/bash'; GROUPS = 'deploy'; PRIVGROUPS = ''; SUDOERS = 'none'; AUTHKEY = 'present' }
        $plan = ConvertTo-DeployUserPlan -Target $t -Local $local -Probe $probe
        @(Get-DeployPlanBlocker -Plan $plan).Count | Should -Be 0
        $plan.Actions.Count | Should -Be 1
    }

    It "una cuenta existente en docker es un bloqueante con el comando para quitarla" {
        $probe = New-Probe @{ USER = 'exists'; GROUPS = 'deploy docker'; PRIVGROUPS = 'docker'; SUDOERS = 'none'; AUTHKEY = 'absent' }
        $plan = ConvertTo-DeployUserPlan -Target $t -Local $missingLocal -Probe $probe
        $b = @(Get-DeployPlanBlocker -Plan $plan)
        $b.Count | Should -Be 1
        $b[0] | Should -Match 'sudo gpasswd -d deploy docker'
    }

    It "una cuenta existente con reglas de sudo es un bloqueante" {
        $probe = New-Probe @{ USER = 'exists'; GROUPS = 'deploy'; PRIVGROUPS = ''; SUDOERS = 'has-rules'; AUTHKEY = 'absent' }
        @(Get-DeployPlanBlocker -Plan (ConvertTo-DeployUserPlan -Target $t -Local $missingLocal -Probe $probe)).Count | Should -Be 1
    }

    It "el administrador sin sudo es un bloqueante" {
        $plan = ConvertTo-DeployUserPlan -Target $t -Local $missingLocal -Probe (New-Probe @{ ADMINSUDO = 'none' })
        (Get-Row $plan 'Estado del servidor' 'Sudo admin').Level | Should -Be 'error'
    }

    It "sudo con clave es un aviso, no un bloqueante" {
        $plan = ConvertTo-DeployUserPlan -Target $t -Local $missingLocal -Probe (New-Probe @{ ADMINSUDO = 'password' })
        (Get-Row $plan 'Estado del servidor' 'Sudo admin').Level | Should -Be 'warn'
        @(Get-DeployPlanBlocker -Plan $plan).Count | Should -Be 0
    }

    It "sin conexión al servidor es un bloqueante" {
        $probe = ConvertFrom-DeployUserProbe -Lines @('Connection refused')
        $b = @(Get-DeployPlanBlocker -Plan (ConvertTo-DeployUserPlan -Target $t -Local $missingLocal -Probe $probe))
        $b[0] | Should -Match 'ssh web'
    }

    It "un alias con otros datos o una llave rota son bloqueantes" {
        $local = [pscustomobject]@{ KeyState = 'broken'; KeyBlob = ''; AliasState = 'mismatch'; AliasDetail = 'HostName 192.0.2.99' }
        @(Get-DeployPlanBlocker -Plan (ConvertTo-DeployUserPlan -Target $t -Local $local -Probe (New-Probe))).Count | Should -Be 2
    }
}

Describe "New-DeployUser — interfaz" {
    BeforeAll { Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force }

    It "se exporta con -User 'deploy' por defecto" {
        $cmd = Get-Command New-DeployUser -ErrorAction Stop
        $cmd.Parameters.ContainsKey('User') | Should -BeTrue
        (Get-Content $cmd.ScriptBlock.File -Raw) | Should -Match "\[string\]\`$User = 'deploy'"
    }

    It "tiene -Plan y -Apply en conjuntos de parámetros distintos" {
        $sets = (Get-Command New-DeployUser).ParameterSets.Name
        $sets | Should -Contain 'Plan'
        $sets | Should -Contain 'Apply'
    }
}
