# DartApiHelpers.Tests.ps1
# ADR 0022: helpers de Publish-DartApi. Puros salvo los que usan un repo git temporal o tar.

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"
    . "$PSScriptRoot/../Private/NodeServiceProbe.ps1"
    . "$PSScriptRoot/../Private/DartApiHelpers.ps1"

    function New-TempDir {
        $d = Join-Path ([IO.Path]::GetTempPath()) ("dartapi_" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $d | Out-Null
        return $d
    }
}

Describe "Read-DartPubspec" {
    BeforeEach { $script:dir = New-TempDir }
    AfterEach { Remove-Item $script:dir -Recurse -Force -ErrorAction SilentlyContinue }

    It "reads name and version" {
        Set-Content "$script:dir/pubspec.yaml" "name: myapi`ndescription: x`nversion: 1.2.3`n"
        $p = Read-DartPubspec -Path "$script:dir/pubspec.yaml"
        $p.Name | Should -Be 'myapi'
        $p.Version | Should -Be '1.2.3'
        $p.BaseVersion | Should -Be '1.2.3'
    }

    It "keeps a capitalised package name as declared" {
        Set-Content "$script:dir/pubspec.yaml" "name: MyApi`nversion: 0.1.0`n"
        (Read-DartPubspec -Path "$script:dir/pubspec.yaml").Name | Should -Be 'MyApi'
    }

    It "drops build metadata from BaseVersion but keeps it in Version" {
        Set-Content "$script:dir/pubspec.yaml" "name: myapi`nversion: 1.2.3+45`n"
        $p = Read-DartPubspec -Path "$script:dir/pubspec.yaml"
        $p.Version | Should -Be '1.2.3+45'
        $p.BaseVersion | Should -Be '1.2.3'
    }

    It "strips quotes and trailing comments" {
        Set-Content "$script:dir/pubspec.yaml" "name: 'myapi'   # el paquete`nversion: `"2.0.0`"`n"
        $p = Read-DartPubspec -Path "$script:dir/pubspec.yaml"
        $p.Name | Should -Be 'myapi'
        $p.Version | Should -Be '2.0.0'
    }

    It "ignores a nested name: (only top-level keys are the package identity)" {
        Set-Content "$script:dir/pubspec.yaml" "executables:`n  name: other`nname: myapi`nversion: 1.0.0`n"
        (Read-DartPubspec -Path "$script:dir/pubspec.yaml").Name | Should -Be 'myapi'
    }

    It "fails when name is missing" {
        Set-Content "$script:dir/pubspec.yaml" "version: 1.0.0`n"
        { Read-DartPubspec -Path "$script:dir/pubspec.yaml" } | Should -Throw "*name:*"
    }

    It "fails when version is missing" {
        Set-Content "$script:dir/pubspec.yaml" "name: myapi`n"
        { Read-DartPubspec -Path "$script:dir/pubspec.yaml" } | Should -Throw "*version:*"
    }

    It "fails when the file does not exist" {
        { Read-DartPubspec -Path "$script:dir/nope.yaml" } | Should -Throw "*pubspec.yaml*"
    }
}

Describe "Resolve-DartApiConfig" {
    BeforeAll {
        $script:pub = [pscustomobject]@{ Name = 'myapi'; Version = '1.2.3+4'; BaseVersion = '1.2.3' }
    }

    It "defaults: pm2, bin/server.dart, no sudo, health 6x3, empty basePath" {
        $c = Resolve-DartApiConfig -PublishConfig @{} -Pubspec $script:pub
        $c.Name | Should -Be 'myapi'
        $c.Version | Should -Be '1.2.3'
        $c.ProcessManager | Should -Be 'pm2'
        $c.Entrypoint | Should -Be 'bin/server.dart'
        $c.UseSudo | Should -BeFalse
        $c.HealthRetries | Should -Be 6
        $c.HealthInterval | Should -Be 3
        $c.BasePath | Should -Be ''
        @($c.SharedPaths).Count | Should -Be 0
    }

    It "accepts a null publish config" {
        (Resolve-DartApiConfig -PublishConfig $null -Pubspec $script:pub).ProcessManager | Should -Be 'pm2'
    }

    It "name: in publish.yaml overrides the pubspec name" {
        $c = Resolve-DartApiConfig -PublishConfig @{ name = 'gateway' } -Pubspec $script:pub
        $c.Name | Should -Be 'gateway'
        $c.NameFromOverride | Should -BeTrue
    }

    It "flags a capitalised pubspec name and clears the flag with a lower-case override" {
        $cap = [pscustomobject]@{ Name = 'MyApi'; Version = '1.0.0'; BaseVersion = '1.0.0' }
        $a = Resolve-DartApiConfig -PublishConfig @{} -Pubspec $cap
        $a.Name | Should -Be 'MyApi'
        $a.NameHasUppercase | Should -BeTrue
        $b = Resolve-DartApiConfig -PublishConfig @{ name = 'myapi' } -Pubspec $cap
        $b.Name | Should -Be 'myapi'
        $b.NameHasUppercase | Should -BeFalse
    }

    It "rejects a name that cannot be a service/path name" {
        { Resolve-DartApiConfig -PublishConfig @{ name = 'my api; rm' } -Pubspec $script:pub } | Should -Throw "*no es válido*"
        { Resolve-DartApiConfig -PublishConfig @{ name = '../x' } -Pubspec $script:pub } | Should -Throw "*no es válido*"
    }

    It "reads runtime: processManager, entrypoint, useSudo, sharedPaths" {
        $c = Resolve-DartApiConfig -Pubspec $script:pub -PublishConfig @{
            runtime = @{ processManager = 'systemd'; entrypoint = './bin/main.dart'; useSudo = $true; sharedPaths = @('.env', 'certs/') }
        }
        $c.ProcessManager | Should -Be 'systemd'
        $c.Entrypoint | Should -Be 'bin/main.dart'
        $c.UseSudo | Should -BeTrue
        $c.SharedPaths | Should -Be @('.env', 'certs')
    }

    It "rejects an unsupported process manager" {
        { Resolve-DartApiConfig -Pubspec $script:pub -PublishConfig @{ runtime = @{ processManager = 'docker' } } } |
            Should -Throw "*no soportado*"
    }

    It "rejects an absolute or parent-relative entrypoint" {
        { Resolve-DartApiConfig -Pubspec $script:pub -PublishConfig @{ runtime = @{ entrypoint = '/abs/server.dart' } } } | Should -Throw "*relativa*"
        { Resolve-DartApiConfig -Pubspec $script:pub -PublishConfig @{ runtime = @{ entrypoint = '../x/server.dart' } } } | Should -Throw "*relativa*"
    }

    It "reads health.retries and health.interval" {
        $c = Resolve-DartApiConfig -Pubspec $script:pub -PublishConfig @{ health = @{ retries = 10; interval = 5 } }
        $c.HealthRetries | Should -Be 10
        $c.HealthInterval | Should -Be 5
    }

    It "rejects a non-positive or non-numeric health value" {
        { Resolve-DartApiConfig -Pubspec $script:pub -PublishConfig @{ health = @{ retries = 0 } } } | Should -Throw "*health.retries*"
        { Resolve-DartApiConfig -Pubspec $script:pub -PublishConfig @{ health = @{ interval = 'abc' } } } | Should -Throw "*health.interval*"
    }

    It "reads api.basePath normalised (the only source: there is no package.json)" {
        (Resolve-DartApiConfig -Pubspec $script:pub -PublishConfig @{ api = @{ basePath = 'api/' } }).BasePath | Should -Be '/api'
        (Resolve-DartApiConfig -Pubspec $script:pub -PublishConfig @{ api = @{ basePath = '/' } }).BasePath | Should -Be ''
    }

    It "exposes runtime.env / restart for the pm2 ecosystem" {
        $c = Resolve-DartApiConfig -Pubspec $script:pub -PublishConfig @{ runtime = @{ env = @{ TZ = 'UTC' }; restart = 'on-failure'; restartDelaySec = 9 } }
        $c.RuntimeEnv['TZ'] | Should -Be 'UTC'
        $c.Restart | Should -Be 'on-failure'
        $c.RestartDelaySec | Should -Be 9
    }

    It "parses a real publish.yaml document" -Skip:(-not (Get-Module -ListAvailable powershell-yaml)) {
        Import-Module powershell-yaml
        $yaml = @"
name: myapi
runtime:
  processManager: pm2
  entrypoint: bin/server.dart
api:
  basePath: /api
health:
  retries: 8
  interval: 2
"@
        $cap = [pscustomobject]@{ Name = 'MyApi'; Version = '3.0.0'; BaseVersion = '3.0.0' }
        $c = Resolve-DartApiConfig -Pubspec $cap -PublishConfig ($yaml | ConvertFrom-Yaml)
        $c.Name | Should -Be 'myapi'
        $c.BasePath | Should -Be '/api'
        $c.HealthRetries | Should -Be 8
        $c.HealthInterval | Should -Be 2
    }
}

Describe "Test-DartSdkVersion (compuerta de compilacion cruzada, Dart >= 3.8)" {

    It "accepts the real 'dart --version' output of 3.9.2" {
        $r = Test-DartSdkVersion -VersionOutput 'Dart SDK version: 3.9.2 (stable) (Wed Aug 13 2025 +0000) on "windows_x64"'
        $r.Ok | Should -BeTrue
        $r.Version | Should -Be ([version]'3.9.2')
        $r.Text | Should -Match '3\.9\.2'
    }

    It "rejects 3.7.x with a message naming the requirement" {
        $r = Test-DartSdkVersion -VersionOutput 'Dart SDK version: 3.7.2 (stable) (Tue Mar 11 2025 +0000) on "linux_x64"'
        $r.Ok | Should -BeFalse
        $r.Version | Should -Be ([version]'3.7.2')
        $r.Text | Should -Match '3\.8'
        $r.Text | Should -Match 'compilación cruzada'
    }

    It "accepts exactly 3.8.0 (the boundary)" {
        (Test-DartSdkVersion -VersionOutput 'Dart SDK version: 3.8.0 (stable)').Ok | Should -BeTrue
    }

    It "rejects 3.7.99 and 2.19.6" {
        (Test-DartSdkVersion -VersionOutput 'Dart SDK version: 3.7.99 (stable)').Ok | Should -BeFalse
        (Test-DartSdkVersion -VersionOutput 'Dart SDK version: 2.19.6 (stable)').Ok | Should -BeFalse
    }

    It "compares numerically, not as text (3.10 > 3.8)" {
        (Test-DartSdkVersion -VersionOutput 'Dart SDK version: 3.10.1 (stable)').Ok | Should -BeTrue
    }

    It "accepts a pre-release suffix" {
        (Test-DartSdkVersion -VersionOutput 'Dart SDK version: 3.9.0-edge.abc (dev)').Ok | Should -BeTrue
    }

    It "rejects text it cannot interpret (no version, no guarantee)" {
        $r = Test-DartSdkVersion -VersionOutput 'command not found'
        $r.Ok | Should -BeFalse
        $r.Version | Should -BeNullOrEmpty
        (Test-DartSdkVersion -VersionOutput '').Ok | Should -BeFalse
    }

    It "honours a custom minimum" {
        (Test-DartSdkVersion -VersionOutput 'Dart SDK version: 3.9.2 (stable)' -MinimumVersion '3.10.0').Ok | Should -BeFalse
    }

    It "the minimum is 3.8.0" {
        Get-DartMinimumVersion | Should -Be ([version]'3.8.0')
    }
}

Describe "Get-DartCompileArguments" {
    It "targets linux/x64 and bakes APP_VERSION" {
        $a = Get-DartCompileArguments -Entrypoint 'bin/server.dart' -OutputPath '/tmp/x/bin/server' -AppVersion '1.2.3'
        $a | Should -Be @('compile', 'exe', 'bin/server.dart', '-o', '/tmp/x/bin/server', '--target-os=linux', '--target-arch=x64', '-DAPP_VERSION=1.2.3')
    }
}

Describe "Test-ElfBinary" {
    BeforeEach { $script:dir = New-TempDir }
    AfterEach { Remove-Item $script:dir -Recurse -Force -ErrorAction SilentlyContinue }

    It "accepts a file starting with 0x7F ELF" {
        [IO.File]::WriteAllBytes("$script:dir/ok", [byte[]](0x7F, 0x45, 0x4C, 0x46, 2, 1, 1, 0))
        Test-ElfBinary -Path "$script:dir/ok" | Should -BeTrue
    }

    It "rejects a Windows executable (MZ)" {
        [IO.File]::WriteAllBytes("$script:dir/exe", [byte[]](0x4D, 0x5A, 0x90, 0x00, 3, 0, 0, 0))
        Test-ElfBinary -Path "$script:dir/exe" | Should -BeFalse
    }

    It "rejects a file shorter than 4 bytes, an empty file and a missing file" {
        [IO.File]::WriteAllBytes("$script:dir/short", [byte[]](0x7F, 0x45))
        New-Item "$script:dir/empty" -ItemType File | Out-Null
        Test-ElfBinary -Path "$script:dir/short" | Should -BeFalse
        Test-ElfBinary -Path "$script:dir/empty" | Should -BeFalse
        Test-ElfBinary -Path "$script:dir/missing" | Should -BeFalse
    }
}

Describe "Resolve-DartReleaseIdentity (release id y arbol sucio, como Publish-NodeApi)" {
    BeforeEach {
        $script:repo = New-TempDir
        git -C $script:repo init -q 2>&1 | Out-Null
        git -C $script:repo config user.email 't@example.com'
        git -C $script:repo config user.name 't'
        git -C $script:repo config commit.gpgsign false
        Set-Content "$script:repo/pubspec.yaml" "name: myapi`nversion: 1.2.3`n"
        git -C $script:repo add -A 2>&1 | Out-Null
        git -C $script:repo commit -q -m init 2>&1 | Out-Null
        $script:sha = (git -C $script:repo rev-parse --short HEAD).Trim()
    }
    AfterEach { Remove-Item $script:repo -Recurse -Force -ErrorAction SilentlyContinue }

    It "clean tree: v{version}+{sha} via Get-ReleaseId" {
        $r = Resolve-DartReleaseIdentity -ProjectRoot $script:repo -Version '1.2.3'
        $r.ReleaseId | Should -Be "v1.2.3+$script:sha"
        $r.ReleaseId | Should -Be (Get-ReleaseId -Version '1.2.3' -ShortSha $script:sha)
        $r.GitSha | Should -Be $script:sha
        $r.Dirty | Should -BeFalse
        $r.InGitRepo | Should -BeTrue
    }

    It "drops build metadata of the version" {
        (Resolve-DartReleaseIdentity -ProjectRoot $script:repo -Version '1.2.3+45').ReleaseId | Should -Be "v1.2.3+$script:sha"
    }

    It "dirty tree without -AllowDirty fails and names the escape hatch" {
        Set-Content "$script:repo/new.txt" 'x'
        { Resolve-DartReleaseIdentity -ProjectRoot $script:repo -Version '1.2.3' } | Should -Throw "*-AllowDirty*"
    }

    It "dirty tree with -AllowDirty tags the release -dirty" {
        Set-Content "$script:repo/new.txt" 'x'
        $r = Resolve-DartReleaseIdentity -ProjectRoot $script:repo -Version '1.2.3' -AllowDirty 3>$null
        $r.ReleaseId | Should -Be "v1.2.3+$script:sha-dirty"
        $r.Dirty | Should -BeTrue
    }

    It "-Lenient (used by -Plan) never throws: it reports the dirty release" {
        Set-Content "$script:repo/new.txt" 'x'
        $r = Resolve-DartReleaseIdentity -ProjectRoot $script:repo -Version '1.2.3' -Lenient
        $r.ReleaseId | Should -Be "v1.2.3+$script:sha-dirty"
        $r.Dirty | Should -BeTrue
    }

    It "outside a git repository the release is just v{version}" {
        $plain = New-TempDir
        try {
            $r = Resolve-DartReleaseIdentity -ProjectRoot $plain -Version '2.0.0'
            $r.ReleaseId | Should -Be 'v2.0.0'
            $r.InGitRepo | Should -BeFalse
            $r.GitSha | Should -Be ''
        } finally { Remove-Item $plain -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It "in a monorepo the guard is scoped to the project subtree" {
        New-Item -ItemType Directory "$script:repo/api", "$script:repo/other" | Out-Null
        Set-Content "$script:repo/api/pubspec.yaml" "name: myapi`nversion: 1.0.0`n"
        git -C $script:repo add -A 2>&1 | Out-Null
        git -C $script:repo commit -q -m sub 2>&1 | Out-Null
        Set-Content "$script:repo/other/wip.txt" 'x'
        (Resolve-DartReleaseIdentity -ProjectRoot "$script:repo/api" -Version '1.0.0').Dirty | Should -BeFalse
    }
}

Describe "New-DartApiPackage" -Skip:(-not (Get-Command tar -ErrorAction SilentlyContinue)) {
    BeforeEach {
        $script:dir = New-TempDir
        [IO.File]::WriteAllBytes("$script:dir/server", [byte[]](0x7F, 0x45, 0x4C, 0x46, 1, 2, 3, 4))
        $script:tgz = "$script:dir/out.tar.gz"
    }
    AfterEach { Remove-Item $script:dir -Recurse -Force -ErrorAction SilentlyContinue }

    It "packs bin/server and .env, stripping MACSS_DEPLOY_* from the env" {
        New-DartApiPackage -BinaryPath "$script:dir/server" -OutTarball $script:tgz -EnvLines @('# prod', 'PORT=4321', 'MACSS_DEPLOY_SSH_ALIAS=prod', 'DB_HOST=db.example.com')
        $names = @(& tar -tzf $script:tgz | ForEach-Object { ($_ -replace '^\./', '').TrimEnd('/') })
        $names | Should -Contain 'bin/server'
        $names | Should -Contain '.env'

        $x = Join-Path $script:dir 'x'
        New-Item -ItemType Directory $x | Out-Null
        & tar -xzf $script:tgz -C $x
        $envText = Get-Content "$x/.env" -Raw
        $envText | Should -Match 'PORT=4321'
        $envText | Should -Match 'DB_HOST=db.example.com'
        $envText | Should -Not -Match 'MACSS_DEPLOY'
        $envText | Should -Not -Match "`r"
        [IO.File]::ReadAllBytes("$x/bin/server")[0..3] | Should -Be @(0x7F, 0x45, 0x4C, 0x46)
    }

    It "does not include .env when it is a sharedPath (EnvLines null)" {
        New-DartApiPackage -BinaryPath "$script:dir/server" -OutTarball $script:tgz -EnvLines $null
        $names = @(& tar -tzf $script:tgz | ForEach-Object { ($_ -replace '^\./', '').TrimEnd('/') })
        $names | Should -Contain 'bin/server'
        $names | Should -Not -Contain '.env'
    }
}

Describe "New-Pm2EcosystemJson -Interpreter (binario nativo)" {
    It "declares interpreter none and cwd = current for the app" {
        $json = New-Pm2EcosystemJson -AppName 'myapi' -Entrypoint 'bin/server' -WorkingDir '/opt/app/myapi/current' `
            -RuntimeEnv @{ TZ = 'UTC' } -Interpreter 'none' | ConvertFrom-Json
        $app = $json.apps[0]
        $app.name | Should -Be 'myapi'
        $app.script | Should -Be 'bin/server'
        $app.interpreter | Should -Be 'none'
        $app.cwd | Should -Be '/opt/app/myapi/current'
        $app.env.TZ | Should -Be 'UTC'
    }

    It "applies the interpreter to every process" {
        $json = New-Pm2EcosystemJson -AppName 'myapi' -Entrypoint 'bin/server' -WorkingDir '/opt/app/myapi/current' `
            -Processes @(@{ name = 'a' }, @{ name = 'b' }) -Interpreter 'none' | ConvertFrom-Json
        @($json.apps | Where-Object { $_.interpreter -eq 'none' }).Count | Should -Be 2
    }

    It "without -Interpreter the output has no interpreter key (Node unchanged)" {
        $json = New-Pm2EcosystemJson -AppName 'api' -Entrypoint 'dist/main.js' -WorkingDir '/opt/app/api/current' -RuntimeEnv @{ A = '1' }
        $json | Should -Not -Match 'interpreter'
    }
}

Describe "Bash scripts rendered for Dart (Manage-NodeProcess.sh, Install-NodeApi.sh, Healthcheck.sh)" {

    It "Manage: renders INTERPRETER none and keeps the port guard" {
        $s = Get-BashScript -ScriptName 'Manage-NodeProcess.sh' -Placeholders @{
            '__NAME__' = 'myapi'; '__PROCESS_MANAGER__' = 'pm2'; '__ENTRY_PATH__' = '/opt/app/myapi/current/bin/server'
            '__WORKING_DIR__' = '/opt/app/myapi/current'; '__ENV_FILE__' = '/opt/app/myapi/current/.env'
            '__PORT__' = '4321'; '__USER__' = 'deploy'; '__INTERPRETER__' = 'none'
        }
        $s | Should -Match 'INTERPRETER="none"'
        $s | Should -Match '--interpreter none'
        $s | Should -Match 'ENTRY_PATH="/opt/app/myapi/current/bin/server"'
        $s | Should -Match 'WORKING_DIR="/opt/app/myapi/current"'
        $s | Should -Match 'wait_port_free "\$PORT"'
        $s | Should -Match 'ExecStart=\$EXEC_START'
        $s | Should -Match 'EXEC_START="\$ENTRY_PATH"'
    }

    It "Manage: without __INTERPRETER__ the script is the Node one (placeholder defaults to node)" {
        $s = Get-BashScript -ScriptName 'Manage-NodeProcess.sh' -Placeholders @{ '__NAME__' = 'api' }
        $s | Should -Match 'INTERPRETER="node";; esac'
        $s | Should -Match 'EXEC_START="\$NODE_BIN \$ENTRY_PATH"'
    }

    It "Healthcheck: renders retries and interval, non-numeric values fall back to 6 and 2" {
        $s = Get-BashScript -ScriptName 'Healthcheck.sh' -Placeholders @{ '__HEALTHURL__' = 'http://127.0.0.1:4321/api/health'; '__RETRIES__' = '9'; '__INTERVAL__' = '4' }
        $s | Should -Match 'max_tries="9"'
        $s | Should -Match 'sleep_time="4"'
        $s | Should -Match "curl [^\n]*\\\n[^\n]*'http://127\.0\.0\.1:4321/api/health'"
        $d = Get-BashScript -ScriptName 'Healthcheck.sh' -Placeholders @{ '__HEALTHURL__' = 'http://127.0.0.1:1/health' }
        $d | Should -Match 'max_tries=6;; esac'
        $d | Should -Match 'sleep_time=2;; esac'
    }

    It "Install: node check can be skipped and the entrypoint made executable" {
        $s = Get-BashScript -ScriptName 'Install-NodeApi.sh' -Placeholders @{
            '__NAME__' = 'myapi'; '__VERSION__' = '1.0.0'; '__REMOTE_ROOT__' = '/opt/app'; '__NODE_VERSION__' = 'none'
            '__USER__' = 'deploy'; '__USE_SUDO__' = '0'; '__ENTRYPOINT__' = 'bin/server'; '__RELEASE_ID__' = 'v1.0.0+abc'
            '__GIT_SHA__' = 'abc'; '__SHARED_PATHS__' = ''; '__EXECUTABLE__' = '1'; '__ENV_IN_TARBALL__' = '1'; '__CMDLET__' = 'Publish-DartApi'
        }
        $s | Should -Match 'NODE_VERSION_REQ="none"'
        $s | Should -Match 'EXECUTABLE="1"'
        $s | Should -Match 'ENV_IN_TARBALL="1"'
        $s | Should -Match 'CMDLET="Publish-DartApi"'
        $s | Should -Match 'chmod \+x'
    }
}

Describe "New-DartApiPlanProbeScript" {
    It "probes current, release, service and shared paths" {
        $s = New-DartApiPlanProbeScript -RemoteRoot '/opt/app' -AppName 'myapi' -Release 'v1.0.0+abc' -ProcessManager 'pm2' -SharedPaths @('.env')
        $s | Should -Match 'readlink "/opt/app/myapi/current"'
        $s | Should -Match '/opt/app/myapi/releases/v1\.0\.0\+abc'
        $s | Should -Match 'SERVICE:'
        $s | Should -Match 'pm2 describe myapi'
        $s | Should -Match 'SHARED:\.env:missing'
    }

    It "uses systemctl for systemd and has no SHARED probe without sharedPaths" {
        $s = New-DartApiPlanProbeScript -RemoteRoot '/opt/app' -AppName 'myapi' -Release 'v1.0.0' -ProcessManager 'systemd'
        $s | Should -Match 'systemctl is-active --quiet myapi'
        $s | Should -Not -Match 'SHARED:'
    }
}

Describe "Add-EnvDeployKey -PortDefault" {
    BeforeEach { $script:dir = New-TempDir }
    AfterEach { Remove-Item $script:dir -Recurse -Force -ErrorAction SilentlyContinue }

    It "seeds PORT without NODE_ENV" {
        Add-EnvDeployKey -Path "$script:dir/.env" -EnvLabel 'x' -PortDefault | Should -Be 'created'
        $c = Get-Content "$script:dir/.env" -Raw
        $c | Should -Match 'PORT=8080'
        $c | Should -Not -Match 'NODE_ENV'
    }
}
