# SshAccessPrimaryGroup.Tests.ps1
# The scripts that write authorized_keys must hand the files to the target user and that
# user's PRIMARY group. The primary group is not always named after the user: accounts
# that come from a directory service (e.g. 'user@example.local') usually have a shared
# primary group whose name contains spaces. `chown user:user` fails there with
# "invalid group", after the key was already written, so the cmdlet reported a failure
# and never registered the Host alias.
#
# These tests run the real bash scripts against stub `getent`, `id` and `chown` commands:
# the stub `chown` accepts only the numeric uid:gid of the target user, like a real system
# where no group is named after the user.

# Evaluated at discovery time (BeforeAll runs later), so -Skip: can see it.
$script:BashPath = $null
if ($IsWindows -or $env:OS -eq 'Windows_NT') {
    $gitBash = Join-Path $env:ProgramFiles 'Git\bin\bash.exe'
    if (Test-Path $gitBash) { $script:BashPath = $gitBash }
} else {
    $cmd = Get-Command bash -ErrorAction SilentlyContinue
    if ($cmd) { $script:BashPath = $cmd.Source }
}

BeforeAll {
    . "$PSScriptRoot/../Private/PublishHelpers.ps1"

    $script:Bash = $null
    if ($IsWindows -or $env:OS -eq 'Windows_NT') {
        $gitBash = Join-Path $env:ProgramFiles 'Git\bin\bash.exe'
        if (Test-Path $gitBash) { $script:Bash = $gitBash }
    } else {
        $cmd = Get-Command bash -ErrorAction SilentlyContinue
        if ($cmd) { $script:Bash = $cmd.Source }
    }

    function script:Write-LfFile {
        param([string]$Path, [string]$Content)
        [System.IO.File]::WriteAllText($Path, ($Content -replace "`r`n", "`n"), [System.Text.UTF8Encoding]::new($false))
    }

    # Builds a sandbox: a fake home, stub commands and a runner that puts the stubs first
    # in PATH. Returns the paths the assertions need.
    function script:New-Sandbox {
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ("macss_sshgrp_" + [guid]::NewGuid().ToString('N'))
        $stubs = Join-Path $root 'stubs'
        $home_ = Join-Path $root 'home'
        New-Item -ItemType Directory -Path $stubs, $home_ -Force | Out-Null
        $rootU = $root -replace '\\', '/'

        # The home goes out as a POSIX path: a drive letter's colon would break the
        # passwd line (fields are colon-separated).
        Write-LfFile (Join-Path $stubs 'getent') @"
#!/bin/bash
home=`$(cygpath -u "$rootU/home" 2>/dev/null || echo "$rootU/home")
echo "user@example.local:x:1000:513::`$home:/bin/bash"
"@
        Write-LfFile (Join-Path $stubs 'id') @'
#!/bin/bash
case "$1" in
    -u)  echo 1000 ;;
    -g)  echo 513 ;;
    -un) echo "user@example.local" ;;
    -gn) echo "domain users@example.local" ;;
    *)   echo "uid=1000 gid=513" ;;
esac
'@
        # Like a system with no group named after the user: only uid:gid is accepted.
        Write-LfFile (Join-Path $stubs 'chown') @"
#!/bin/bash
printf '%s\n' "`$*" >> "$rootU/chown.log"
for a in "`$@"; do
    case "`$a" in
        -*) ;;
        *:*) [ "`$a" = "1000:513" ] || { echo "chown: invalid group: '`$a'" >&2; exit 1; } ;;
    esac
done
exit 0
"@
        Write-LfFile (Join-Path $root 'run.sh') @'
#!/bin/bash
stubs=$(cygpath -u "$1" 2>/dev/null || echo "$1")
chmod +x "$stubs"/* 2>/dev/null
PATH="$stubs:$PATH" bash "$2"
'@
        [pscustomobject]@{ Root = $root; Stubs = $stubs; Home = $home_; ChownLog = (Join-Path $root 'chown.log') }
    }

    function script:Invoke-InSandbox {
        param($Sandbox, [string]$ScriptContent)
        $scriptPath = Join-Path $Sandbox.Root 'target.sh'
        Write-LfFile $scriptPath $ScriptContent
        $out = & $script:Bash ((Join-Path $Sandbox.Root 'run.sh') -replace '\\', '/') ($Sandbox.Stubs -replace '\\', '/') ($scriptPath -replace '\\', '/') 2>&1
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($out | Out-String) }
    }
}

Describe "authorized_keys ownership uses the user's primary group" {

    It "Install-AuthorizedKey.sh succeeds when no group is named after the user" -Skip:(-not $script:BashPath) {
        $sb = New-Sandbox
        try {
            $content = Get-BashScript -ScriptName 'Install-AuthorizedKey.sh' -Placeholders @{
                '__TARGET_USER__' = 'user@example.local'
                '__PUBKEY__'      = 'ssh-ed25519 AAAATESTBLOB user@example'
                '__USE_SUDO__'    = '0'
            }
            $r = Invoke-InSandbox -Sandbox $sb -ScriptContent $content

            $r.ExitCode | Should -Be 0 -Because $r.Output
            $r.Output | Should -Match 'AUTHKEY:added'
            $r.Output | Should -Match 'AUTHKEY:ok'
            (Get-Content $sb.ChownLog -Raw) | Should -Match '(?m)^-R 1000:513 .*/home/\.ssh\s*$'
            (Get-Content (Join-Path $sb.Home '.ssh/authorized_keys') -Raw) | Should -Match 'AAAATESTBLOB'
        } finally {
            Remove-Item $sb.Root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It "Remove-AuthorizedKey.sh succeeds when no group is named after the user" -Skip:(-not $script:BashPath) {
        $sb = New-Sandbox
        try {
            $ssh = Join-Path $sb.Home '.ssh'
            New-Item -ItemType Directory -Path $ssh -Force | Out-Null
            Write-LfFile (Join-Path $ssh 'authorized_keys') "ssh-ed25519 AAAAKEEP keep@example`nssh-ed25519 AAAADROP drop@example`n"

            $content = Get-BashScript -ScriptName 'Remove-AuthorizedKey.sh' -Placeholders @{
                '__TARGET_USER__' = 'user@example.local'
                '__MATCH_MODE__'  = 'blob'
                '__MATCH_VALUE__' = 'AAAADROP'
                '__USE_SUDO__'    = '0'
                '__FORCE__'       = '0'
            }
            $r = Invoke-InSandbox -Sandbox $sb -ScriptContent $content

            $r.ExitCode | Should -Be 0 -Because $r.Output
            $r.Output | Should -Match 'REMOVED:1'
            $r.Output | Should -Match 'AUTHKEY:ok'
            (Get-Content $sb.ChownLog -Raw) | Should -Match '(?m)^1000:513 .*authorized_keys\.new\.\d+\s*$'
            $left = Get-Content (Join-Path $ssh 'authorized_keys') -Raw
            $left | Should -Match 'AAAAKEEP'
            $left | Should -Not -Match 'AAAADROP'
        } finally {
            Remove-Item $sb.Root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
