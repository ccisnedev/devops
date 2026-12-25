# WindowsPowerShell51Syntax.Tests.ps1
# Issue #164: el manifiesto declara PowerShellVersion = '5.1', así que todo lo que el
# módulo carga debe poder leerse en Windows PowerShell 5.1. Se usa el analizador de
# powershell.exe: el de PowerShell 7 acepta la sintaxis que 5.1 rechaza. ParseFile
# además decodifica el archivo como lo hace 5.1 (un archivo sin BOM se lee como ANSI).
# Solo analiza, no ejecuta. Donde no hay powershell.exe (Linux, macOS) se omite.

Describe 'El módulo se puede leer en Windows PowerShell 5.1' {

    It 'ningún archivo de Private/ ni de Functions/ tiene errores de sintaxis' -Skip:(-not (Get-Command powershell.exe -ErrorAction SilentlyContinue)) {
        $root  = (Resolve-Path "$PSScriptRoot/..").Path
        $files = @(Get-ChildItem (Join-Path $root 'Private'), (Join-Path $root 'Functions') -Filter *.ps1 -Recurse) +
            @(Get-Item (Join-Path $root 'macss-devops.psm1'))

        $list   = ($files | ForEach-Object { "'" + ($_.FullName -replace "'", "''") + "'" }) -join ','
        $script = @"
`$ProgressPreference = 'SilentlyContinue'
foreach (`$path in @($list)) {
    `$tokens = `$null; `$errors = `$null
    [void][System.Management.Automation.Language.Parser]::ParseFile(`$path, [ref]`$tokens, [ref]`$errors)
    foreach (`$e in `$errors) { "ERROR `$(Split-Path `$path -Leaf):`$(`$e.Extent.StartLineNumber) `$(`$e.ErrorId)" }
    'LEIDO'
}
"@
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
        $output  = @(& powershell.exe -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand $encoded)

        # Si powershell.exe no llegó a analizar todo, la lista vacía de errores no dice nada.
        @($output -eq 'LEIDO').Count | Should -Be $files.Count
        @($output -like 'ERROR *') -join "`n" | Should -BeNullOrEmpty
    }
}
