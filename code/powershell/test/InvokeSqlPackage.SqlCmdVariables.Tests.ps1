# InvokeSqlPackage.SqlCmdVariables.Tests.ps1
# Contrato de variables SQLCMD de Invoke-SqlPackage (7.0.0): el dacpac declara las variables, el
# env file las provee con SQLVAR_<Nombre>, y -Plan/-Script/-Apply abortan antes de llamar a
# sqlpackage si falta alguna.
#
# Por que: sqlpackage NO falla cuando una variable declarada llega sin valor. El dacpac la guarda
# vacia, sqlpackage publica los objetos con '' en lugar de $(Variable) y el despliegue sale en
# verde con el contenido equivocado.

BeforeAll {
    Get-Module 'macss-devops' -All | Remove-Module -Force -ErrorAction SilentlyContinue
    Import-Module "$PSScriptRoot/../macss-devops.psd1" -Force

    # Un dacpac es un zip. El model.xml replica el que genera Microsoft.Build.Sql: namespace por
    # defecto, <Header> y un CustomData Category="SqlCmdVariables" con un <Metadata> por variable.
    function script:New-TestDacpac {
        param(
            [Parameter(Mandatory)][string]$Path,
            # Nombre -> valor por defecto (cadena vacia si no tiene)
            [hashtable]$Variables = @{},
            [switch]$SinBloque
        )
        $metadatos = ($Variables.GetEnumerator() | Sort-Object Name | ForEach-Object {
            "`t`t`t<Metadata Name=`"$($_.Key)`" Value=`"$($_.Value)`" />"
        }) -join "`n"
        $bloque = if ($SinBloque) { '' } else {
            "`t`t<CustomData Category=`"SqlCmdVariables`" Type=`"SqlCmdVariable`">`n$metadatos`n`t`t</CustomData>"
        }
        $model = @"
<?xml version="1.0" encoding="utf-8"?>
<DataSchemaModel FileFormatVersion="1.2" SchemaVersion="2.9" DspName="Microsoft.Data.Tools.Schema.Sql.Sql160DatabaseSchemaProvider" CollationLcid="1033" CollationCaseSensitive="True" xmlns="http://schemas.microsoft.com/sqlserver/dac/Serialization/2012/02">
`t<Header>
`t`t<CustomData Category="AnsiNulls">
`t`t`t<Metadata Name="AnsiNulls" Value="True" />
`t`t</CustomData>
$bloque
`t</Header>
`t<Model>
`t</Model>
</DataSchemaModel>
"@
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        if (Test-Path $Path) { Remove-Item $Path -Force }
        $zip = [System.IO.Compression.ZipFile]::Open($Path, 'Create')
        try {
            $entry = $zip.CreateEntry('model.xml')
            $writer = [System.IO.StreamWriter]::new($entry.Open(), [System.Text.UTF8Encoding]::new($false))
            $writer.Write($model)
            $writer.Dispose()
        }
        finally { $zip.Dispose() }
    }

    $script:tmpRoot = Join-Path ([IO.Path]::GetTempPath()) "SqlVar_$(Get-Random)"
    New-Item -ItemType Directory -Path $script:tmpRoot -Force | Out-Null
}

AfterAll {
    Remove-Item $script:tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-DacpacSqlCmdVariable' {

    It 'lista las variables declaradas en model.xml con su valor por defecto' {
        $dacpac = Join-Path $script:tmpRoot 'a.dacpac'
        New-TestDacpac -Path $dacpac -Variables @{ ApiBaseUrl = ''; ArchivosHost = 'localhost' }

        $vars = InModuleScope macss-devops -Parameters @{ P = $dacpac } { param($P) @(Get-DacpacSqlCmdVariable -DacpacPath $P) }

        $vars.Count | Should -Be 2
        ($vars | Where-Object Name -eq 'ApiBaseUrl').Default | Should -Be ''
        ($vars | Where-Object Name -eq 'ArchivosHost').Default | Should -Be 'localhost'
    }

    It 'un dacpac sin bloque SqlCmdVariables devuelve una lista vacia' {
        $dacpac = Join-Path $script:tmpRoot 'sin.dacpac'
        New-TestDacpac -Path $dacpac -SinBloque

        $vars = InModuleScope macss-devops -Parameters @{ P = $dacpac } { param($P) @(Get-DacpacSqlCmdVariable -DacpacPath $P) }

        $vars.Count | Should -Be 0
    }

    It 'un archivo que no es un dacpac falla con un mensaje que nombra el archivo' {
        $falso = Join-Path $script:tmpRoot 'falso.dacpac'
        'no es un zip' | Set-Content $falso

        { InModuleScope macss-devops -Parameters @{ P = $falso } { param($P) Get-DacpacSqlCmdVariable -DacpacPath $P } } |
            Should -Throw '*falso.dacpac*'
    }
}

Describe 'Test-SqlCmdVariableContract' {

    BeforeAll {
        $script:dacpac = Join-Path $script:tmpRoot 'c.dacpac'
        New-TestDacpac -Path $script:dacpac -Variables @{ ApiBaseUrl = ''; ArchivosHost = ''; Moneda = 'PEN' }

        # Devuelve el flujo de advertencias como texto (3>&1); los errores se propagan.
        function script:Invoke-Contract {
            param([hashtable]$EnvVars, [string]$EnvFile = '.env.uat', [string]$ProjectRoot = $script:tmpRoot, [switch]$WarnExample)
            InModuleScope macss-devops -Parameters @{ D = $script:dacpac; E = $EnvVars; F = $EnvFile; R = $ProjectRoot; W = [bool]$WarnExample } {
                param($D, $E, $F, $R, $W)
                Test-SqlCmdVariableContract -DacpacPath $D -EnvVars $E -EnvFile $F -ProjectRoot $R -WarnExample:$W
            }
        }
    }

    It 'pasa cuando el env file trae todas las variables sin valor por defecto' {
        { Invoke-Contract -EnvVars @{ SQLVAR_ApiBaseUrl = 'http://api'; SQLVAR_ArchivosHost = 'h' } } | Should -Not -Throw
    }

    It 'aborta y lista TODAS las que faltan, nombrando el env file' {
        $msg = try { Invoke-Contract -EnvVars @{ DB_SERVER = 'x' } -EnvFile '.env.demo'; '' } catch { $_.Exception.Message }
        $msg | Should -BeLike 'Faltan variables SQLCMD en .env.demo:*'
        $msg | Should -BeLike '*SQLVAR_ApiBaseUrl*'
        $msg | Should -BeLike '*SQLVAR_ArchivosHost*'
        $msg | Should -BeLike '*Las declara el .sqlproj; agréguelas al env file.*'
    }

    It 'no lista la variable que si se proveyo' {
        $msg = try { Invoke-Contract -EnvVars @{ SQLVAR_ApiBaseUrl = 'http://api' }; '' } catch { $_.Exception.Message }
        $msg | Should -BeLike '*SQLVAR_ArchivosHost*'
        $msg | Should -Not -BeLike '*SQLVAR_ApiBaseUrl*'
    }

    It 'una variable presente pero vacia cuenta como faltante' {
        $msg = try { Invoke-Contract -EnvVars @{ SQLVAR_ApiBaseUrl = ''; SQLVAR_ArchivosHost = '   ' }; '' } catch { $_.Exception.Message }
        $msg | Should -BeLike '*SQLVAR_ApiBaseUrl*'
        $msg | Should -BeLike '*SQLVAR_ArchivosHost*'
    }

    It 'un valor por defecto no vacio en el dacpac se respeta' {
        $msg = try { Invoke-Contract -EnvVars @{ DB_SERVER = 'x' }; '' } catch { $_.Exception.Message }
        $msg | Should -BeLike '*SQLVAR_ApiBaseUrl*'
        $msg | Should -Not -BeLike '*SQLVAR_Moneda*'
    }

    It 'el nombre de la variable no distingue mayusculas' {
        { Invoke-Contract -EnvVars @{ SQLVAR_apibaseurl = 'a'; SQLVAR_ARCHIVOSHOST = 'b' } } | Should -Not -Throw
    }

    It 'un SQLVAR_* que el dacpac no declara solo advierte' {
        $out = Invoke-Contract -EnvVars @{ SQLVAR_ApiBaseUrl = 'a'; SQLVAR_ArchivosHost = 'b'; SQLVAR_Sobrante = 'z' } 3>&1
        ($out | Out-String) | Should -BeLike '*SQLVAR_Sobrante*'
    }

    It 'un dacpac sin variables no exige nada' {
        $vacio = Join-Path $script:tmpRoot 'vacio.dacpac'
        New-TestDacpac -Path $vacio -SinBloque
        {
            InModuleScope macss-devops -Parameters @{ D = $vacio; R = $script:tmpRoot } {
                param($D, $R)
                Test-SqlCmdVariableContract -DacpacPath $D -EnvVars @{} -EnvFile '.env' -ProjectRoot $R
            }
        } | Should -Not -Throw
    }

    Context '.env.example' {
        BeforeEach {
            $script:proj = Join-Path $script:tmpRoot "p_$(Get-Random)"
            New-Item -ItemType Directory -Path $script:proj | Out-Null
        }

        It 'con -WarnExample advierte si al .env.example le falta una SQLVAR_ declarada' {
            "DB_SERVER=`nSQLVAR_ApiBaseUrl=`n" | Set-Content (Join-Path $script:proj '.env.example')
            $out = Invoke-Contract -EnvVars @{ SQLVAR_ApiBaseUrl = 'a'; SQLVAR_ArchivosHost = 'b' } -ProjectRoot $script:proj -WarnExample 3>&1
            $texto = $out | Out-String
            $texto | Should -BeLike '*.env.example*'
            $texto | Should -BeLike '*SQLVAR_ArchivosHost*'
            $texto | Should -Not -BeLike '*SQLVAR_ApiBaseUrl*'
        }

        It 'la advertencia del .env.example no aborta' {
            "DB_SERVER=`n" | Set-Content (Join-Path $script:proj '.env.example')
            { Invoke-Contract -EnvVars @{ SQLVAR_ApiBaseUrl = 'a'; SQLVAR_ArchivosHost = 'b' } -ProjectRoot $script:proj -WarnExample 3>$null } |
                Should -Not -Throw
        }

        It 'sin -WarnExample no mira el .env.example' {
            "DB_SERVER=`n" | Set-Content (Join-Path $script:proj '.env.example')
            $out = Invoke-Contract -EnvVars @{ SQLVAR_ApiBaseUrl = 'a'; SQLVAR_ArchivosHost = 'b' } -ProjectRoot $script:proj 3>&1
            ($out | Out-String) | Should -Not -BeLike '*.env.example*'
        }

        It 'sin .env.example no advierte' {
            $out = Invoke-Contract -EnvVars @{ SQLVAR_ApiBaseUrl = 'a'; SQLVAR_ArchivosHost = 'b' } -ProjectRoot $script:proj -WarnExample 3>&1
            ($out | Out-String) | Should -Not -BeLike '*.env.example*'
        }

        It 'no compara el resto de las claves del env file' {
            "SQLVAR_ApiBaseUrl=`nSQLVAR_ArchivosHost=`nSQLVAR_Moneda=PEN`n" | Set-Content (Join-Path $script:proj '.env.example')
            $out = Invoke-Contract -EnvVars @{ SQLVAR_ApiBaseUrl = 'a'; SQLVAR_ArchivosHost = 'b'; DB_SERVER = 'x'; OTRA = '1' } -ProjectRoot $script:proj -WarnExample 3>&1
            ($out | Out-String).Trim() | Should -BeNullOrEmpty
        }
    }
}

# El contrato corre en las tres acciones que pasan /v: y antes de llamar a sqlpackage. dotnet y
# sqlpackage se simulan: la prueba verifica el orden y que el cmdlet corte, no el motor.
Describe 'Invoke-SqlPackage aplica el contrato de variables SQLCMD' {

    BeforeAll {
        function script:New-TestProject {
            param([string]$EnvContent, [hashtable]$Variables)
            $dir = Join-Path $script:tmpRoot "proj_$(Get-Random)"
            New-Item -ItemType Directory -Path (Join-Path $dir 'bin/Debug') -Force | Out-Null
            "<Project><PropertyGroup><Name>SampleDb</Name></PropertyGroup></Project>" | Set-Content (Join-Path $dir 'SampleDb.sqlproj')
            "properties:`n  BlockOnPossibleDataLoss: true" | Set-Content (Join-Path $dir 'sqlpackage.yaml')
            $EnvContent | Set-Content (Join-Path $dir '.env.uat')
            New-TestDacpac -Path (Join-Path $dir 'bin/Debug/SampleDb.dacpac') -Variables $Variables
            $dir
        }
        $script:envBase = "DB_SERVER=srv`nDB_USER=u`nDB_PASSWORD=p`n"

        # Pester solo simula comandos que existen. En el runner de CI no hay sqlpackage (ni,
        # a veces, dotnet): se definen funciones vacias para que Mock tenga que reemplazar.
        $script:stubs = @()
        foreach ($cmd in 'dotnet', 'sqlpackage') {
            if (-not (Get-Command $cmd -ErrorAction SilentlyContinue)) {
                New-Item -Path "function:global:$cmd" -Value { } | Out-Null
                $script:stubs += $cmd
            }
        }
    }

    AfterAll {
        foreach ($cmd in $script:stubs) { Remove-Item "function:global:$cmd" -ErrorAction SilentlyContinue }
    }

    BeforeEach {
        Mock dotnet { $global:LASTEXITCODE = 0 } -ModuleName macss-devops
        Mock sqlpackage { $global:LASTEXITCODE = 0 } -ModuleName macss-devops
        Mock Show-DeployReport { } -ModuleName macss-devops
    }

    It '-<Accion> aborta sin llamar a sqlpackage cuando faltan variables' -ForEach @(
        @{ Accion = 'Plan' }, @{ Accion = 'Script' }, @{ Accion = 'Apply' }
    ) {
        $dir = New-TestProject -EnvContent $script:envBase -Variables @{ ApiBaseUrl = ''; ArchivosHost = '' }
        Push-Location $dir
        try {
            $params = @{ $Accion = $true; EnvFile = '.env.uat' }
            if ($Accion -eq 'Apply') { $params['AutoApprove'] = $true }
            { Invoke-SqlPackage @params 6>$null } | Should -Throw '*Faltan variables SQLCMD en .env.uat: SQLVAR_ApiBaseUrl, SQLVAR_ArchivosHost*'
        }
        finally { Pop-Location }
        Should -Invoke sqlpackage -ModuleName macss-devops -Times 0 -Exactly
    }

    It '-Script con todas las variables llega a sqlpackage con /v:' {
        $dir = New-TestProject -EnvContent ($script:envBase + "SQLVAR_ApiBaseUrl=http://api`nSQLVAR_ArchivosHost=h`n") -Variables @{ ApiBaseUrl = ''; ArchivosHost = '' }
        Push-Location $dir
        try { Invoke-SqlPackage -Script -EnvFile .env.uat 6>$null }
        finally { Pop-Location }
        Should -Invoke sqlpackage -ModuleName macss-devops -Times 1 -Exactly -ParameterFilter {
            $args -contains '/v:ApiBaseUrl=http://api' -and $args -contains '/v:ArchivosHost=h'
        }
    }

    It '-Plan advierte si el .env.example no declara una SQLVAR_ del dacpac' {
        $dir = New-TestProject -EnvContent ($script:envBase + "SQLVAR_ApiBaseUrl=a`n") -Variables @{ ApiBaseUrl = '' }
        "DB_SERVER=`n" | Set-Content (Join-Path $dir '.env.example')
        Push-Location $dir
        try { $out = Invoke-SqlPackage -Plan -EnvFile .env.uat 3>&1 6>$null }
        finally { Pop-Location }
        ($out | Out-String) | Should -BeLike '*.env.example*SQLVAR_ApiBaseUrl*'
    }

    It '-Extract no valida variables SQLCMD' {
        $dir = New-TestProject -EnvContent $script:envBase -Variables @{ ApiBaseUrl = '' }
        Push-Location $dir
        try { { Invoke-SqlPackage -Extract -EnvFile .env.uat 6>$null } | Should -Not -Throw }
        finally { Pop-Location }
    }
}
