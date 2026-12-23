# OraSchemaHelpers.ps1
# Soporte de Invoke-OraSchema: despliegue declarativo de un esquema de Oracle (ADR 0025).
#
# Tres piezas, separadas para poder probar la comparación sin una base:
#   repositorio  los archivos .sql se leen a un modelo (funciones puras)
#   catálogo     el diccionario de Oracle se lee al mismo modelo (única parte con red)
#   comparación  de los dos modelos sale el plan: pasos con su SQL exacto (función pura)
#
# No se usa DBMS_METADATA_DIFF: su uso exige la licencia del Change Management Pack.
# La comparación es propia y se hace sobre las vistas del diccionario.
#
# El driver es ODP.NET administrado (Oracle.ManagedDataAccess.Core), fijado por versión
# y por hash. Conecta desde Oracle 11.2 hasta las versiones actuales.

$script:OraSchemaDriverPackage = 'Oracle.ManagedDataAccess.Core'
$script:OraSchemaDriverVersion = '23.26.401'
$script:OraSchemaDriverSha512  = '0e0411e3f405d53f4e2a341401f42724f64294896763d602036d2d86e3f8925ed98d83846ec55309a975513e9a641f2f249fcc344d48340bc1a7d1fc76a1606a'

$script:OraSchemaExtensions = @('.sql', '.pks', '.pkb', '.tps', '.tpb')
$script:OraSchemaCodeKinds  = @('TYPE', 'PACKAGE', 'FUNCTION', 'PROCEDURE', 'PACKAGE BODY', 'TYPE BODY', 'TRIGGER')

$script:OraSchemaRx = [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, Singleline, CultureInvariant'
# Nombre con esquema opcional. Entre comillas se respeta tal cual; sin comillas va en mayúsculas.
$script:OraSchemaQName  = '(?:(?:"(?<sq>[^"]+)"|(?<su>[\w$#]+))\s*\.\s*)?(?:"(?<nq>[^"]+)"|(?<nu>[\w$#]+))'
$script:OraSchemaQName2 = '(?:(?:"(?<tsq>[^"]+)"|(?<tsu>[\w$#]+))\s*\.\s*)?(?:"(?<tq>[^"]+)"|(?<tu>[\w$#]+))'

$q = "'"
# Una cadena, un identificador entre comillas y un comentario son un solo token: así un
# punto y coma o un paréntesis dentro de ellos no parte la sentencia.
# También el literal q'[...]' de Oracle, que admite comillas simples adentro. Lo que no
# entra en ninguna forma (una comilla sin cerrar) queda como token de un solo carácter.
$qlit = "[nN]?[qQ]$q(?:\[[\s\S]*?\]|\{[\s\S]*?\}|\([\s\S]*?\)|<[\s\S]*?>|(?<d>[^\s\[\{\(<])[\s\S]*?\k<d>)$q"
$script:OraSchemaTokenRegex = [regex]::new("$qlit|$q(?:[^$q]|$q$q)*$q|`"[^`"]*`"|--[^\n]*|/\*[\s\S]*?\*/|[();,]|(?:(?![nN]?[qQ]$q)[^$q`"();,\-/])+|[\s\S]", 'Compiled')
$script:OraSchemaQLiteral   = [regex]::new("^[nN]?[qQ]$q")
Remove-Variable qlit
$script:OraSchemaLeadRegex  = [regex]::new('^(?:\s+|--[^\n]*(?:\n|$)|/\*[\s\S]*?\*/)*')
$script:OraSchemaSlashRegex = [regex]::new('^[ \t]*/[ \t]*$', 'Multiline')
$script:OraSchemaCodeHead   = 'CREATE\s+(?:OR\s+REPLACE\s+)?(?:(?:NON)?EDITIONABLE\s+)?(?<k>PACKAGE\s+BODY|TYPE\s+BODY|PACKAGE|PROCEDURE|FUNCTION|TRIGGER|TYPE)\s+'
$script:OraSchemaCodeRegex  = [regex]::new('^' + $script:OraSchemaCodeHead + $script:OraSchemaQName, $script:OraSchemaRx)
# Una cabecera de objeto PL/SQL al inicio de una línea: después de una "/" es un segundo objeto.
$script:OraSchemaUnitLine   = [regex]::new('^[ \t]*' + $script:OraSchemaCodeHead, [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, Multiline, CultureInvariant')
$script:OraSchemaViewHead   = [regex]::new('^CREATE\s+(?:OR\s+REPLACE\s+)?(?:(?:NO\s+)?FORCE\s+)?(?:(?:NON)?EDITIONABLE\s+)?VIEW\b', $script:OraSchemaRx)
# Cabecera del código envuelto: "<largo original> <largo del texto envuelto>", en hexadecimal.
$script:OraSchemaWrapLength = [regex]::new('\bwrapped[ \t]*\na000000\n[\s\S]*?^[0-9a-f]+ (?<n>[0-9a-f]+)\n', [System.Text.RegularExpressions.RegexOptions]'Multiline, CultureInvariant')
Remove-Variable q

# ─── utilidades puras ───────────────────────────────────────────────────────────────

function New-OraSchemaMap {
    # Oracle distingue mayúsculas en los nombres entre comillas; una hashtable de PowerShell no.
    return [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
}

function ConvertTo-OraSchemaText {
    param($Value)
    if ($null -eq $Value -or $Value -is [System.DBNull]) { return '' }
    return [string]$Value
}

function Get-OraSchemaQuoted {
    param([string]$Schema, [string]$Name)
    return ('"{0}"."{1}"' -f $Schema, $Name)
}

function Split-OraSchemaStatement {
    <#
    .SYNOPSIS
        Parte un texto SQL en sentencias, por el punto y coma que las termina.
    #>
    [OutputType([string[]])]
    param([AllowEmptyString()][string]$Text)

    $list = New-Object System.Collections.Generic.List[string]
    $sb = New-Object System.Text.StringBuilder
    foreach ($m in $script:OraSchemaTokenRegex.Matches($Text)) {
        $v = $m.Value
        if ($v -eq ';') {
            $s = $sb.ToString().Trim()
            if ($s -and $s -ne '/') { $list.Add($s) }
            [void]$sb.Clear()
            continue
        }
        # Los comentarios antes de una sentencia no son parte de ella.
        if ($sb.Length -eq 0 -and ($v.StartsWith('--') -or $v.StartsWith('/*') -or $v.Trim().Length -eq 0)) { continue }
        [void]$sb.Append($v)
    }
    $s = $sb.ToString().Trim()
    if ($s -and $s -ne '/') { $list.Add($s) }
    return , $list.ToArray()
}

function Get-OraSchemaParenGroup {
    <#
    .SYNOPSIS
        Devuelve el primer grupo entre paréntesis de un texto: lo anterior, lo de adentro y lo que sigue.
    #>
    param([string]$Text)

    $depth = 0; $start = -1
    foreach ($m in $script:OraSchemaTokenRegex.Matches($Text)) {
        if ($m.Value -eq '(') {
            if ($depth -eq 0) { $start = $m.Index }
            $depth++
        }
        elseif ($m.Value -eq ')') {
            $depth--
            if ($depth -eq 0) {
                return @{
                    Before = $Text.Substring(0, $start)
                    Inner  = $Text.Substring($start + 1, $m.Index - $start - 1)
                    After  = $Text.Substring($m.Index + 1)
                }
            }
        }
    }
    return $null
}

function Split-OraSchemaList {
    <#
    .SYNOPSIS
        Parte una lista por las comas que no están dentro de paréntesis ni de cadenas.
    #>
    [OutputType([string[]])]
    param([AllowEmptyString()][string]$Text)

    $items = New-Object System.Collections.Generic.List[string]
    $depth = 0; $last = 0
    foreach ($m in $script:OraSchemaTokenRegex.Matches($Text)) {
        $v = $m.Value
        if ($v -eq '(') { $depth++ }
        elseif ($v -eq ')') { $depth-- }
        elseif ($v -eq ',' -and $depth -eq 0) {
            $items.Add($Text.Substring($last, $m.Index - $last).Trim())
            $last = $m.Index + 1
        }
    }
    $tail = $Text.Substring($last).Trim()
    if ($tail) { $items.Add($tail) }
    return , $items.ToArray()
}

function ConvertTo-OraSchemaNameList {
    # '"A", "B"' -> 'A,B'
    param([AllowEmptyString()][string]$Text)
    $names = foreach ($item in (Split-OraSchemaList -Text $Text)) {
        if ($item -match '^"([^"]+)"$') { $Matches[1] } else { $item.ToUpperInvariant() }
    }
    return (@($names) -join ',')
}

function ConvertTo-OraSchemaNormal {
    <#
    .SYNOPSIS
        Normaliza los espacios de un texto SQL sin tocar el contenido de las cadenas ni de
        los identificadores entre comillas.
    .DESCRIPTION
        Space    un espacio por cada tramo de blancos (el texto que se envía a Oracle)
        Compact  sin blancos (clave de comparación: el formato no es un cambio)
        Expr     sin blancos, en mayúsculas y sin comillas en los identificadores que no las
                 necesitan: upper(a) y UPPER("A") son la misma expresión
        Los comentarios se descartan.
    #>
    [OutputType([string])]
    param([AllowEmptyString()][string]$Text, [ValidateSet('Space', 'Compact', 'Expr')][string]$Mode = 'Compact')

    $sb = New-Object System.Text.StringBuilder
    foreach ($m in $script:OraSchemaTokenRegex.Matches($Text)) {
        $v = $m.Value
        if ($v.Length -gt 1) {
            if ($v[0] -eq "'" -or $script:OraSchemaQLiteral.IsMatch($v)) { [void]$sb.Append($v); continue }
            if ($v[0] -eq '"') {
                if ($Mode -eq 'Expr' -and $v -cmatch '^"[A-Z][A-Z0-9_$#]*"$') { [void]$sb.Append($v.Substring(1, $v.Length - 2)) }
                else { [void]$sb.Append($v) }
                continue
            }
            if ($v.StartsWith('--') -or $v.StartsWith('/*')) {
                if ($Mode -eq 'Space') { [void]$sb.Append(' ') }
                continue
            }
        }
        switch ($Mode) {
            'Space'   { [void]$sb.Append(($v -replace '\s+', ' ')) }
            'Compact' { [void]$sb.Append(($v -replace '\s+', '')) }
            'Expr'    { [void]$sb.Append(($v -replace '\s+', '').ToUpperInvariant()) }
        }
    }
    return $sb.ToString().Trim()
}

function ConvertTo-OraSchemaCompact {
    # Forma de comparación de una expresión: sin espacios. Las diferencias de formato no son cambios.
    param([AllowEmptyString()][string]$Text)
    return (ConvertTo-OraSchemaNormal -Text $Text -Mode Compact)
}

function Test-OraSchemaOpenQuote {
    # Una comilla sin cerrar: lo que sigue no se puede partir en sentencias con seguridad.
    param([AllowEmptyString()][string]$Text)
    foreach ($m in $script:OraSchemaTokenRegex.Matches($Text)) { if ($m.Value -eq "'" -or $m.Value -eq '"') { return $true } }
    return $false
}

function Remove-OraSchemaOwner {
    <#
    .SYNOPSIS
        Quita el prefijo del propio esquema de una expresión ya normalizada en modo Expr.
    .DESCRIPTION
        Oracle guarda la expresión de un índice con el esquema antepuesto a cada función
        ("APP"."F"("COL")) aunque el archivo diga f(col). Las cadenas no se tocan.
    #>
    param([AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$Schema)
    $pattern = "'(?:[^']|'')*'|(?<![\w$#.`"])" + [regex]::Escape($Schema.ToUpperInvariant()) + '\.'
    return [regex]::Replace($Text, $pattern, [System.Text.RegularExpressions.MatchEvaluator] { param($m) if ($m.Value[0] -eq "'") { $m.Value } else { '' } })
}

function Test-OraSchemaViewStar {
    <#
    .SYNOPSIS
        Dice si la consulta de una vista usa "*" o "alias.*" en su lista de columnas principal.
    .DESCRIPTION
        Oracle guarda esa vista con el asterisco ya expandido ("select * from t" queda como
        select "A","B" from t), así que el archivo nunca coincidiría con el servidor. Dentro
        de una subconsulta el asterisco se guarda tal cual y no cuenta.
    #>
    param([AllowEmptyString()][string]$Text)
    $sb = New-Object System.Text.StringBuilder
    $depth = 0
    foreach ($m in $script:OraSchemaTokenRegex.Matches($Text)) {
        $v = $m.Value
        if ($v -eq '(') { if ($depth -eq 0) { [void]$sb.Append('(') }; $depth++; continue }
        if ($v -eq ')') { $depth--; if ($depth -eq 0) { [void]$sb.Append(')') }; continue }
        if ($depth -gt 0) { continue }
        if ($v.Length -gt 1 -and ($v[0] -eq "'" -or $v.StartsWith('--') -or $v.StartsWith('/*') -or $script:OraSchemaQLiteral.IsMatch($v))) { [void]$sb.Append(' '); continue }
        [void]$sb.Append($v)
    }
    return ($sb.ToString() -match '(?i)(?:\bSELECT\s+(?:DISTINCT\s+|UNIQUE\s+|ALL\s+)?|,\s*|\.\s*)\*\s*(?:,|\bFROM\b)')
}

function Get-OraSchemaSlashLine {
    # Las líneas con solo "/" que están fuera de cadenas y comentarios.
    param([AllowEmptyString()][string]$Text)
    $slashes = @{}
    foreach ($m in $script:OraSchemaTokenRegex.Matches($Text)) { if ($m.Value -eq '/') { $slashes[$m.Index] = $true } }
    return @(foreach ($line in $script:OraSchemaSlashRegex.Matches($Text)) { if ($slashes.ContainsKey($Text.IndexOf('/', $line.Index))) { $line } })
}

function ConvertTo-OraSchemaTypeKey {
    <#
    .SYNOPSIS
        Lleva un tipo de columna a una forma única para compararlo.
    .DESCRIPTION
        "NUMBER(18)" y "NUMBER(18,0)" son el mismo tipo, igual que "INTEGER" y "NUMBER(*,0)".
    #>
    [OutputType([string])]
    param([AllowEmptyString()][string]$Type)

    $t = ($Type -replace '\s+', '').ToUpperInvariant()
    $t = $t -replace '^VARCHAR\(', 'VARCHAR2('
    $t = $t -replace '^(N?VARCHAR2|N?CHAR|RAW)\((\d+)BYTE\)$', '$1($2)'
    $t = $t -replace '^(?:NUMERIC|DECIMAL|DEC)(?=\(|$)', 'NUMBER'
    $t = $t -replace '^NUMBER\((\d+|\*)\)$', 'NUMBER($1,0)'
    $t = $t -replace '^(?:INTEGER|INT|SMALLINT)$', 'NUMBER(*,0)'
    $t = $t -replace '^FLOAT$', 'FLOAT(126)'
    $t = $t -replace '^(N?CHAR)$', '$1(1)'
    return $t
}

function ConvertTo-OraSchemaDefaultKey {
    param([AllowEmptyString()][string]$Default)
    $d = ConvertTo-OraSchemaNormal -Text $Default -Mode Space
    if ($d -ieq 'NULL') { return '' }
    return $d
}

function Get-OraSchemaSourceBody {
    <#
    .SYNOPSIS
        Devuelve el cuerpo comparable de un objeto PL/SQL: el texto que sigue a su nombre.
    .DESCRIPTION
        Oracle guarda la fuente sin "CREATE OR REPLACE" y con el nombre como se escribió;
        el archivo lo trae completo y con el esquema. Se compara lo que viene después del
        nombre, sin los espacios al final de cada línea. Devuelve $null si no reconoce la cabecera.
    #>
    param([AllowEmptyString()][string]$Text, [switch]$Stored)

    $t = $Text.Replace("`r`n", "`n").Replace("`r", "`n")
    $head = if ($Stored) { '^\s*(?:PACKAGE\s+BODY|TYPE\s+BODY|PACKAGE|PROCEDURE|FUNCTION|TRIGGER|TYPE)\s+' } else { '^\s*' + $script:OraSchemaCodeHead }
    $m = [regex]::Match($t, $head + $script:OraSchemaQName, $script:OraSchemaRx)
    if (-not $m.Success) { return $null }
    $body = $t.Substring($m.Length)
    return ([regex]::Replace($body, '[ \t]+(?=\n)', '')).Trim().TrimEnd([char]0).Trim()
}

function ConvertTo-OraSchemaViewText {
    param([AllowEmptyString()][string]$Text)
    $t = $Text.Replace("`r`n", "`n").Replace("`r", "`n")
    return ([regex]::Replace($t, '[ \t]+(?=\n)', '')).Trim().TrimEnd([char]0).Trim()
}

function Get-OraSchemaTextChange {
    <#
    .SYNOPSIS
        Resume en una línea dónde difieren dos textos (para el plan).
    #>
    [OutputType([string])]
    param([AllowEmptyString()][string]$Old, [AllowEmptyString()][string]$New)

    if ($New -match '^\s*wrapped\b' -or $Old -match '^\s*wrapped\b') { return 'código envuelto' }
    $a = $Old -split "`n"; $b = $New -split "`n"
    $p = 0
    while ($p -lt $a.Count -and $p -lt $b.Count -and $a[$p] -ceq $b[$p]) { $p++ }
    $s = 0
    while ($s -lt ($a.Count - $p) -and $s -lt ($b.Count - $p) -and $a[$a.Count - 1 - $s] -ceq $b[$b.Count - 1 - $s]) { $s++ }
    return ('desde la línea {0}: +{1} -{2}' -f ($p + 1), ($b.Count - $p - $s), ($a.Count - $p - $s))
}

# ─── el repositorio: de archivos a modelo ───────────────────────────────────────────

function New-OraSchemaModel {
    return @{
        Tables        = (New-OraSchemaMap)   # nombre -> @{ Name; Columns; Constraints; Sql; File }
        Indexes       = (New-OraSchemaMap)   # nombre -> @{ Name; Table; Key; Sql }
        ForeignKeys   = (New-OraSchemaMap)   # clave  -> @{ Name; Table; Key; Sql }
        Comments      = (New-OraSchemaMap)   # 'T' o 'T.C' -> @{ Target; Text; Sql }
        Sequences     = (New-OraSchemaMap)   # nombre -> @{ Name; Attributes; Sql }
        Views         = (New-OraSchemaMap)   # nombre -> @{ Name; Columns; Text; Sql }
        Synonyms      = (New-OraSchemaMap)   # nombre -> @{ Name; Target; Sql }
        Code          = (New-OraSchemaMap)   # 'TIPO|NOMBRE' -> @{ Kind; Name; Body; Sql }
        TriggerStatus = (New-OraSchemaMap)   # nombre -> @{ Enabled; Sql }
        Problems      = (New-Object System.Collections.Generic.List[string])
        # Solo en el modelo leído del servidor:
        Invalid           = (New-OraSchemaMap)
        ConstraintIndexes = (New-OraSchemaMap)
    }
}

function ConvertFrom-OraSchemaTable {
    <#
    .SYNOPSIS
        Lee un CREATE TABLE a columnas y constraints.
    .DESCRIPTION
        Lo que no interpreta lo devuelve en Problems: una diferencia que la herramienta
        no ve no puede pasar por "sin cambios".
    #>
    param([string]$Sql, [string]$Name)

    $table = @{
        Name = $Name; Sql = $Sql
        Columns = (New-Object System.Collections.Generic.List[object]); ColumnMap = (New-OraSchemaMap)
        Constraints = (New-Object System.Collections.Generic.List[object]); Problems = @()
    }
    $group = Get-OraSchemaParenGroup -Text $Sql
    if (-not $group) {
        $table.Problems += "la tabla $Name no declara columnas entre paréntesis (CREATE TABLE ... AS SELECT no se admite)"
        return $table
    }
    # Lo que sigue a las columnas no se compara (es almacenamiento, frontera del DBA), salvo
    # el particionado, que cambia cómo se crean los índices y no se admite.
    if (([regex]::Replace($group.After, "'(?:[^']|'')*'", "''")) -match '\b(?:SUB)?PARTITION\s+BY\b') {
        $table.Problems += "la tabla $Name está particionada; las tablas particionadas no se admiten"
    }
    $primary = @()
    foreach ($item in (Split-OraSchemaList -Text $group.Inner)) {
        # Se normalizan los espacios fuera de las cadenas: un DEFAULT '  ' llega tal cual a Oracle.
        $one = ConvertTo-OraSchemaNormal -Text $item -Mode Space
        $c = [regex]::Match($one, '^(?:CONSTRAINT\s+(?:"(?<n>[^"]+)"|(?<nu>[\w$#]+))\s+)?(?<k>PRIMARY\s+KEY|UNIQUE|CHECK|FOREIGN\s+KEY)\b\s*(?<rest>.*)$', $script:OraSchemaRx)
        if ($c.Success) {
            $cname = if ($c.Groups['n'].Success) { $c.Groups['n'].Value } elseif ($c.Groups['nu'].Success) { $c.Groups['nu'].Value.ToUpperInvariant() } else { $null }
            $kind = ($c.Groups['k'].Value -replace '\s+', ' ').ToUpperInvariant()
            $inner = Get-OraSchemaParenGroup -Text $c.Groups['rest'].Value
            if ($kind -eq 'FOREIGN KEY' -or -not $inner) {
                $table.Problems += "la tabla $Name declara '$kind' dentro del CREATE TABLE de una forma que no se interpreta; las llaves foráneas van como ALTER TABLE ... ADD CONSTRAINT"
                continue
            }
            if ($kind -eq 'CHECK') { $key = 'C:' + (ConvertTo-OraSchemaCompact -Text $inner.Inner) }
            else {
                $cols = ConvertTo-OraSchemaNameList -Text $inner.Inner
                $key = $kind.Substring(0, 1) + ':' + $cols
                if ($kind -eq 'PRIMARY KEY') { $primary = $cols -split ',' }
            }
            $table.Constraints.Add(@{ Name = $cname; Kind = $kind; Key = $key; Text = $one; Enabled = ($inner.After -notmatch '\bDISABLE\b') })
            continue
        }
        if ($one -match '^SUPPLEMENTAL\s+LOG\b') { continue }

        $col = [regex]::Match($one, '^(?:"(?<nq>[^"]+)"|(?<nu>[\w$#]+))\s+(?<def>.+)$', $script:OraSchemaRx)
        if (-not $col.Success) {
            $table.Problems += "la tabla $Name tiene un elemento que no se interpreta: $one"
            continue
        }
        $colName = if ($col.Groups['nq'].Success) { $col.Groups['nq'].Value } else { $col.Groups['nu'].Value.ToUpperInvariant() }
        $parts = [regex]::Match($col.Groups['def'].Value,
            '^(?<type>.*?)(?:\s+DEFAULT\s+(?<default>.*?))?(?<nn>\s+(?:CONSTRAINT\s+(?:"[^"]+"|[\w$#]+)\s+)?(?<null>NOT\s+NULL|NULL)(?<state>(?:\s+(?:ENABLE|DISABLE|VALIDATE|NOVALIDATE))*))?\s*$', $script:OraSchemaRx)
        $type = $parts.Groups['type'].Value.Trim()
        $default = $parts.Groups['default'].Value.Trim()
        # Lo que queda en el tipo o en el DEFAULT y no es ninguno de los dos se rechaza: si
        # pasara, se compararía como parte del tipo y se enviaría dentro de un MODIFY.
        $unparsed = $type + ' ' + [regex]::Replace($default, "'(?:[^']|'')*'", "''")
        if ($unparsed -match '\b(?:(?:PRIMARY\s+KEY|REFERENCES|UNIQUE|CHECK|CONSTRAINT|NOT\s+NULL|GENERATED|VIRTUAL|ENCRYPT|INVISIBLE|ENABLE|DISABLE|VALIDATE|NOVALIDATE)\b|AS\s*\()') {
            $table.Problems += "la columna $Name.$colName usa una cláusula que no se interpreta ($($Matches[0])); los constraints van a nivel de tabla y las columnas virtuales no se admiten"
        }
        if ($parts.Groups['state'].Value -match '\b(?:DISABLE|NOVALIDATE)\b') {
            $table.Problems += "la columna $Name.$colName declara un NOT NULL deshabilitado o sin validar, que no se admite"
        }
        $column = @{
            Name = $colName; Type = $type; TypeKey = (ConvertTo-OraSchemaTypeKey -Type $type)
            Default = $default; HasDefault = $parts.Groups['default'].Success
            NotNull = ($parts.Groups['null'].Value -match '^NOT'); InPrimaryKey = $false; Text = $one
        }
        if ($table.ColumnMap.ContainsKey($colName)) { $table.Problems += "la tabla $Name declara dos veces la columna $colName"; continue }
        $table.Columns.Add($column); $table.ColumnMap[$colName] = $column
    }
    foreach ($p in $primary) { if ($table.ColumnMap.ContainsKey($p)) { $table.ColumnMap[$p].InPrimaryKey = $true } }
    return $table
}

function Add-OraSchemaStatement {
    <#
    .SYNOPSIS
        Clasifica una sentencia de un archivo y la agrega al modelo del repositorio.
    #>
    param([hashtable]$Model, [string]$Sql, [string]$File, [string]$Schema)

    $rx = $script:OraSchemaRx
    $qn = $script:OraSchemaQName
    $nameOf = {
        param($m)
        $declared = if ($m.Groups['sq'].Success) { $m.Groups['sq'].Value } elseif ($m.Groups['su'].Success) { $m.Groups['su'].Value.ToUpperInvariant() } else { $null }
        if ($declared -and $declared -cne $Schema) {
            $Model.Problems.Add("${File}: declara el esquema '$declared' y este proyecto despliega '$Schema'")
            return $null
        }
        if ($m.Groups['nq'].Success) { return $m.Groups['nq'].Value }
        return $m.Groups['nu'].Value.ToUpperInvariant()
    }
    $put = {
        param($map, $key, $value, $what)
        if ($map.ContainsKey($key)) { $Model.Problems.Add("${File}: $what '$key' ya está declarado en $($map[$key].File)"); return }
        $value.File = $File
        $map[$key] = $value
    }

    $m = $script:OraSchemaCodeRegex.Match($Sql)
    if ($m.Success) {
        $name = & $nameOf $m; if (-not $name) { return }
        $kind = ($m.Groups['k'].Value -replace '\s+', ' ').ToUpperInvariant()
        & $put $Model.Code "$kind|$name" @{ Kind = $kind; Name = $name; Body = (Get-OraSchemaSourceBody -Text $Sql); Sql = $Sql } 'el objeto'
        return
    }
    $m = [regex]::Match($Sql, '^CREATE\s+(?:GLOBAL\s+TEMPORARY\s+)?TABLE\s+' + $qn, $rx)
    if ($m.Success) {
        $name = & $nameOf $m; if (-not $name) { return }
        $table = ConvertFrom-OraSchemaTable -Sql $Sql -Name $name
        foreach ($p in $table.Problems) { $Model.Problems.Add("${File}: $p") }
        & $put $Model.Tables $name $table 'la tabla'
        return
    }
    $m = [regex]::Match($Sql, '^CREATE\s+(?<u>UNIQUE\s+|BITMAP\s+)?INDEX\s+' + $qn + '\s+ON\s+' + $script:OraSchemaQName2, $rx)
    if ($m.Success) {
        $name = & $nameOf $m; if (-not $name) { return }
        $table = if ($m.Groups['tq'].Success) { $m.Groups['tq'].Value } else { $m.Groups['tu'].Value.ToUpperInvariant() }
        $tableOwner = if ($m.Groups['tsq'].Success) { $m.Groups['tsq'].Value } elseif ($m.Groups['tsu'].Success) { $m.Groups['tsu'].Value.ToUpperInvariant() } else { $Schema }
        if ($tableOwner -cne $Schema) { $Model.Problems.Add("${File}: el índice $name es sobre una tabla del esquema '$tableOwner' y este proyecto despliega '$Schema'"); return }
        $group = Get-OraSchemaParenGroup -Text $Sql.Substring($m.Length)
        if (-not $group) { $Model.Problems.Add("${File}: el índice $name no declara columnas"); return }
        $cols = @(foreach ($item in (Split-OraSchemaList -Text $group.Inner)) { Remove-OraSchemaOwner -Schema $Schema -Text (ConvertTo-OraSchemaNormal -Mode Expr -Text ($item -replace '(?i)\s+ASC\s*$', '')) }) -join ','
        $unique = $m.Groups['u'].Value.Trim().ToUpperInvariant()
        if (-not $unique) { $unique = 'NONUNIQUE' }
        & $put $Model.Indexes $name @{ Name = $name; Table = $table; Key = "$unique|$table|$cols"; Sql = $Sql } 'el índice'
        return
    }
    $m = [regex]::Match($Sql, '^COMMENT\s+ON\s+(?<k>TABLE|COLUMN)\s+(?<target>.+?)\s+IS\s+''(?<text>(?:[^'']|'''')*)''\s*$', $rx)
    if ($m.Success) {
        $parts = @([regex]::Matches($m.Groups['target'].Value, '"([^"]+)"|([\w$#]+)') | ForEach-Object { if ($_.Groups[1].Success) { $_.Groups[1].Value } else { $_.Groups[2].Value.ToUpperInvariant() } })
        $isColumn = $m.Groups['k'].Value -ieq 'COLUMN'
        $need = if ($isColumn) { 2 } else { 1 }
        if ($parts.Count -lt $need -or $parts.Count -gt $need + 1) { $Model.Problems.Add("${File}: comentario sin destino reconocible"); return }
        if ($parts.Count -eq $need + 1 -and $parts[0] -cne $Schema) { $Model.Problems.Add("${File}: comenta un objeto del esquema '$($parts[0])' y este proyecto despliega '$Schema'"); return }
        $target = if ($isColumn) { $parts[$parts.Count - 2] + '.' + $parts[$parts.Count - 1] } else { $parts[$parts.Count - 1] }
        & $put $Model.Comments $target @{ Target = $target; Text = $m.Groups['text'].Value.Replace("''", "'"); Sql = $Sql } 'el comentario de'
        return
    }
    $m = [regex]::Match($Sql, '^ALTER\s+TABLE\s+' + $qn + '\s+ADD\s+(?:CONSTRAINT\s+(?:"(?<c>[^"]+)"|(?<cu>[\w$#]+))\s+)?FOREIGN\s+KEY\s*\((?<cols>[^)]*)\)\s*REFERENCES\s+' + $script:OraSchemaQName2 + '\s*\((?<rcols>[^)]*)\)(?<rest>.*)$', $rx)
    if ($m.Success) {
        $table = & $nameOf $m; if (-not $table) { return }
        $cname = if ($m.Groups['c'].Success) { $m.Groups['c'].Value } elseif ($m.Groups['cu'].Success) { $m.Groups['cu'].Value.ToUpperInvariant() } else { $null }
        $rOwner = if ($m.Groups['tsq'].Success) { $m.Groups['tsq'].Value } elseif ($m.Groups['tsu'].Success) { $m.Groups['tsu'].Value.ToUpperInvariant() } else { $Schema }
        $rTable = if ($m.Groups['tq'].Success) { $m.Groups['tq'].Value } else { $m.Groups['tu'].Value.ToUpperInvariant() }
        $rule = if ($m.Groups['rest'].Value -match 'ON\s+DELETE\s+CASCADE') { 'CASCADE' } elseif ($m.Groups['rest'].Value -match 'ON\s+DELETE\s+SET\s+NULL') { 'SET NULL' } else { 'NO ACTION' }
        $key = '{0}({1})->{2}.{3}({4})|{5}' -f $table, (ConvertTo-OraSchemaNameList -Text $m.Groups['cols'].Value), $rOwner, $rTable, (ConvertTo-OraSchemaNameList -Text $m.Groups['rcols'].Value), $rule
        $id = if ($cname) { $cname } else { $key }
        & $put $Model.ForeignKeys $id @{ Name = $cname; Table = $table; Key = $key; Sql = $Sql; Enabled = ($m.Groups['rest'].Value -notmatch '\bDISABLE\b') } 'la llave foránea'
        return
    }
    $m = [regex]::Match($Sql, '^CREATE\s+SEQUENCE\s+' + $qn + '(?<rest>.*)$', $rx)
    if ($m.Success) {
        $name = & $nameOf $m; if (-not $name) { return }
        $rest = $m.Groups['rest'].Value
        $attr = [ordered]@{}
        foreach ($a in @(@('MINVALUE', 'MINVALUE\s+(-?\d+)'), @('MAXVALUE', 'MAXVALUE\s+(-?\d+)'), @('INCREMENT BY', 'INCREMENT\s+BY\s+(-?\d+)'), @('CACHE', '(?<!NO)CACHE\s+(\d+)'))) {
            if ($rest -match $a[1]) { $attr[$a[0]] = $Matches[1] }
        }
        if ($rest -match '\bNOCACHE\b') { $attr['CACHE'] = '0' }
        if ($rest -match '\b(NO)?CYCLE\b') { $attr['CYCLE'] = if ($Matches[1]) { 'N' } else { 'Y' } }
        if ($rest -match '\b(NO)?ORDER\b') { $attr['ORDER'] = if ($Matches[1]) { 'N' } else { 'Y' } }
        & $put $Model.Sequences $name @{ Name = $name; Attributes = $attr; Sql = $Sql } 'la secuencia'
        return
    }
    $m = [regex]::Match($Sql, '^CREATE\s+(?:OR\s+REPLACE\s+)?(?:(?:NO\s+)?FORCE\s+)?(?:(?:NON)?EDITIONABLE\s+)?VIEW\s+' + $qn + '\s*(?:\((?<cols>[^)]*)\)\s*)?AS\s(?<text>.*)$', $rx)
    if ($m.Success) {
        $name = & $nameOf $m; if (-not $name) { return }
        if (Test-OraSchemaViewStar -Text $m.Groups['text'].Value) {
            $Model.Problems.Add("${File}: la vista $name usa '*' en su lista de columnas; Oracle la guarda con las columnas escritas y nunca coincidiría con el archivo: escriba las columnas")
            return
        }
        $cols = if ($m.Groups['cols'].Success) { ConvertTo-OraSchemaNameList -Text $m.Groups['cols'].Value } else { $null }
        & $put $Model.Views $name @{ Name = $name; Columns = $cols; Text = (ConvertTo-OraSchemaViewText -Text $m.Groups['text'].Value); Sql = $Sql } 'la vista'
        return
    }
    $m = [regex]::Match($Sql, '^CREATE\s+(?:OR\s+REPLACE\s+)?(?:(?:NON)?EDITIONABLE\s+)?SYNONYM\s+' + $qn + '\s+FOR\s+(?<target>.+)$', $rx)
    if ($m.Success) {
        $name = & $nameOf $m; if (-not $name) { return }
        # Sin comillas, Oracle guarda el nombre en mayúsculas: otro.tabla es OTRO.TABLA.
        $object, $link = $m.Groups['target'].Value.Trim() -split '@', 2
        $target = @([regex]::Matches($object, '"([^"]+)"|([\w$#]+)') | ForEach-Object { if ($_.Groups[1].Success) { $_.Groups[1].Value } else { $_.Groups[2].Value.ToUpperInvariant() } }) -join '.'
        if ($target -notmatch '\.') { $target = "$Schema.$target" }
        if ($link) { $target += '@' + $link.Trim().Trim('"').ToUpperInvariant() }
        & $put $Model.Synonyms $name @{ Name = $name; Target = $target; Sql = $Sql } 'el sinónimo'
        return
    }
    $m = [regex]::Match($Sql, '^ALTER\s+TRIGGER\s+' + $qn + '\s+(?<st>ENABLE|DISABLE)\s*$', $rx)
    if ($m.Success) {
        $name = & $nameOf $m; if (-not $name) { return }
        & $put $Model.TriggerStatus $name @{ Enabled = ($m.Groups['st'].Value -ieq 'ENABLE'); Sql = $Sql } 'el estado del trigger'
        return
    }
    $first = ($Sql -split "`n")[0]
    if ($first.Length -gt 90) { $first = $first.Substring(0, 90) + '...' }
    $Model.Problems.Add("${File}: sentencia que no se interpreta: $first")
}

function Add-OraSchemaFile {
    <#
    .SYNOPSIS
        Lee el texto de un archivo del repositorio y agrega sus objetos al modelo.
    .DESCRIPTION
        Un objeto PL/SQL por archivo, terminado en una línea con solo "/". Se toma la
        ÚLTIMA de esas líneas: una división puede dejar una "/" sola en medio del código.
    #>
    param([hashtable]$Model, [AllowEmptyString()][string]$Text, [string]$File, [string]$Schema)

    $t = $Text.Replace("`r`n", "`n").Replace("`r", "`n")
    if ($t.Length -gt 0 -and $t[0] -eq [char]0xFEFF) { $t = $t.Substring(1) }
    $body = $t.Substring($script:OraSchemaLeadRegex.Match($t).Length)
    $rest = $body
    $unit = $null
    if ($script:OraSchemaCodeRegex.IsMatch($body)) {
        $slashes = $script:OraSchemaSlashRegex.Matches($body)
        # Sin terminador no se sabe dónde acaba el objeto: lo que siga (un ALTER TRIGGER,
        # otro objeto) se enviaría dentro del CREATE.
        if ($slashes.Count -eq 0) {
            $Model.Problems.Add("${File}: el objeto PL/SQL no termina en una línea con solo '/'")
            return
        }
        if ($script:OraSchemaUnitLine.IsMatch($body, $slashes[0].Index)) {
            $Model.Problems.Add("${File}: declara más de un objeto PL/SQL; va uno por archivo")
            return
        }
        $last = $slashes[$slashes.Count - 1]
        $unit = $body.Substring(0, $last.Index).TrimEnd()
        $rest = $body.Substring($last.Index + $last.Length)
        # En el código envuelto la última línea del texto puede ser una "/": si con ella se
        # completa el largo que declara la cabecera, esa "/" no era el terminador.
        $wrap = $script:OraSchemaWrapLength.Match($unit)
        if ($wrap.Success) {
            $declared = [Convert]::ToInt32($wrap.Groups['n'].Value, 16)
            $actual = $unit.Length - ($wrap.Index + $wrap.Length)
            if ($actual -lt $declared -and ($actual + 2) -eq $declared) {
                $Model.Problems.Add("${File}: el código envuelto no termina en una línea con solo '/' (la última es parte del texto envuelto)")
                return
            }
        }
    }
    if (Test-OraSchemaOpenQuote -Text $rest) {
        $Model.Problems.Add("${File}: tiene una comilla sin cerrar; no se puede partir en sentencias")
        return
    }
    $statements = New-Object System.Collections.Generic.List[string]
    foreach ($s in (Split-OraSchemaStatement -Text $rest)) {
        if ($script:OraSchemaCodeRegex.IsMatch($s)) {
            $Model.Problems.Add("${File}: un objeto PL/SQL va solo en su archivo, al inicio y terminado en una línea con solo '/'")
            return
        }
        # Una "/" final es el terminador de SQL*Plus: no es parte de la sentencia.
        $s = [regex]::Replace($s, '\n[ \t]*/[ \t]*$', '').TrimEnd()
        $inner = Get-OraSchemaSlashLine -Text $s
        if ($inner.Count -gt 0) {
            # Solo una vista puede tener una "/" sola en una línea (una división); en lo
            # demás separa sentencias, y juntas se leerían como una sola.
            $separates = -not $script:OraSchemaViewHead.IsMatch($s)
            foreach ($line in $inner) {
                $after = $s.Substring($line.Index + $line.Length)
                if ($after.Substring($script:OraSchemaLeadRegex.Match($after).Length) -match '^(?:CREATE|ALTER|COMMENT|DROP|GRANT|REVOKE|RENAME|TRUNCATE)\b') { $separates = $true }
            }
            if ($separates) {
                $Model.Problems.Add("${File}: separa sentencias con una línea '/'; cada sentencia SQL termina en ';'")
                return
            }
        }
        if ($s) { $statements.Add($s) }
    }
    if ($null -ne $unit) { Add-OraSchemaStatement -Model $Model -Sql $unit -File $File -Schema $Schema }
    foreach ($s in $statements) { Add-OraSchemaStatement -Model $Model -Sql $s -File $File -Schema $Schema }
}

function Read-OraSchemaRepo {
    <#
    .SYNOPSIS
        Lee la carpeta de un esquema al modelo deseado.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Schema)

    $model = New-OraSchemaModel
    $root = (Resolve-Path -LiteralPath $Path).Path
    $files = [System.IO.Directory]::GetFiles($root, '*', 'AllDirectories') | Sort-Object
    $utf8 = New-Object System.Text.UTF8Encoding($false, $true)
    foreach ($f in $files) {
        if ($script:OraSchemaExtensions -notcontains [System.IO.Path]::GetExtension($f).ToLowerInvariant()) { continue }
        $rel = $f.Substring($root.Length).TrimStart('\', '/').Replace('\', '/')
        # UTF-8 estricto: con otra codificación la Ñ de una cadena llegaría a Oracle como "?".
        try { $text = $utf8.GetString([System.IO.File]::ReadAllBytes($f)) }
        catch { $model.Problems.Add("${rel}: no es UTF-8 válido; guárdelo en UTF-8"); continue }
        Add-OraSchemaFile -Model $model -Text $text -File $rel -Schema $Schema
    }
    foreach ($key in $model.Code.Keys) {
        if ($null -eq $model.Code[$key].Body) { $model.Problems.Add("$($model.Code[$key].File): no se reconoce la cabecera del objeto") }
    }
    return $model
}

# ─── el catálogo: de filas del diccionario a modelo ─────────────────────────────────

function Get-OraSchemaCatalogQuery {
    <#
    .SYNOPSIS
        Consultas al diccionario, por nombre. Es el punto que depende de la versión de Oracle.
    .DESCRIPTION
        Todas valen desde 11.2. Lo que una versión posterior agregue (columnas de identidad,
        columnas invisibles) se incorpora aquí según $Version, sin tocar la comparación.
    #>
    param([string]$Version)

    $skip = 'not like ''BIN$%'''
    return [ordered]@{
        Objects     = "select object_type, object_name, status from all_objects where owner = :o and object_type in ('TABLE','SEQUENCE','VIEW','SYNONYM','PACKAGE','PACKAGE BODY','PROCEDURE','FUNCTION','TRIGGER','TYPE','TYPE BODY') and object_name $skip and object_name not like 'SYS\_PLSQL\_%' escape '\' and object_name not like 'SYSTP%'"
        Tables      = "select table_name from all_tables where owner = :o and dropped = 'NO' and secondary = 'N' and nested = 'NO' and (iot_type is null or iot_type = 'IOT') and table_name not in (select mview_name from all_mviews where owner = :o)"
        Columns     = "select table_name, column_name, data_type, data_type_owner, data_length, char_length, char_used, data_precision, data_scale, nullable, data_default from all_tab_columns where owner = :o and table_name $skip order by table_name, column_id"
        Constraints = "select constraint_name, constraint_type, table_name, search_condition, status, generated, index_name, delete_rule from all_constraints where owner = :o and constraint_type in ('P','U','C','R') and table_name $skip"
        ConsColumns = "select constraint_name, column_name from all_cons_columns where owner = :o and table_name $skip order by constraint_name, position"
        References  = "select c.constraint_name, rc.owner, rc.table_name, rc.column_name from all_constraints c join all_cons_columns rc on rc.owner = c.r_owner and rc.constraint_name = c.r_constraint_name where c.owner = :o and c.constraint_type = 'R' and c.table_name $skip order by c.constraint_name, rc.position"
        Indexes     = "select index_name, table_name, uniqueness, index_type from all_indexes where owner = :o and table_owner = :o and index_type not in ('LOB','IOT - TOP') and generated = 'N' and dropped = 'NO'"
        IndColumns  = "select index_name, column_position, column_name, descend from all_ind_columns where index_owner = :o order by index_name, column_position"
        IndExprs    = "select index_name, column_position, column_expression from all_ind_expressions where index_owner = :o"
        Sequences   = "select sequence_name, to_char(min_value), to_char(max_value), to_char(increment_by), cycle_flag, order_flag, to_char(cache_size) from all_sequences where sequence_owner = :o"
        Views       = "select view_name, text from all_views where owner = :o and view_name $skip"
        Synonyms    = "select synonym_name, table_owner, table_name, db_link from all_synonyms where owner = :o"
        Triggers    = "select trigger_name, status from all_triggers where owner = :o and trigger_name $skip"
        Comments    = "select table_name, null, comments from all_tab_comments where owner = :o and comments is not null and table_name $skip union all select table_name, column_name, comments from all_col_comments where owner = :o and comments is not null and table_name $skip"
        Source      = "select type, name, text from all_source where owner = :o and type in ('PACKAGE','PACKAGE BODY','PROCEDURE','FUNCTION','TRIGGER','TYPE','TYPE BODY') and name $skip and name not like 'SYS\_PLSQL\_%' escape '\' and name not like 'SYSTP%' order by type, name, line"
        Fingerprint = "select to_char(max(last_ddl_time), 'YYYY-MM-DD HH24:MI:SS') || '/' || count(*) from all_objects where owner = :o"
    }
}

function Get-OraSchemaColumnType {
    <#
    .SYNOPSIS
        Arma el tipo de una columna a partir de su fila en ALL_TAB_COLUMNS.
    #>
    [OutputType([string])]
    param([string]$DataType, [string]$Owner, [string]$Length, [string]$CharLength, [string]$CharUsed, [string]$Precision, [string]$Scale)

    # Un tipo alcanzado por un sinónimo público se declara sin dueño.
    if ($Owner -eq 'PUBLIC') { return ('"{0}"' -f $DataType) }
    if ($Owner) { return ('"{0}"."{1}"' -f $Owner, $DataType) }
    switch -Regex ($DataType) {
        '^(VARCHAR2|CHAR)$'   { if ($CharUsed -eq 'C') { return "$DataType($CharLength CHAR)" } else { return "$DataType($CharLength)" } }
        '^(NVARCHAR2|NCHAR)$' { return "$DataType($CharLength)" }
        '^NUMBER$' {
            if (-not $Precision -and -not $Scale) { return 'NUMBER' }
            if (-not $Precision) { return "NUMBER(*,$Scale)" }
            return "NUMBER($Precision,$Scale)"
        }
        '^FLOAT$'          { return "FLOAT($Precision)" }
        '^(RAW|UROWID)$'   { return "$DataType($Length)" }
    }
    return $DataType
}

function ConvertTo-OraSchemaActual {
    <#
    .SYNOPSIS
        Convierte las filas leídas del diccionario al modelo, el mismo que sale del repositorio.
    .DESCRIPTION
        Es pura: recibe las filas y la fuente ya leídas. Así la comparación se prueba sin base.
    #>
    param([Parameter(Mandatory)][hashtable]$Rows, [Parameter(Mandatory)][string]$Schema)

    $model = New-OraSchemaModel
    $txt = { param($v) if ($null -eq $v -or $v -is [System.DBNull]) { '' } else { [string]$v } }

    foreach ($r in $Rows.Tables) {
        $name = [string]$r[0]
        $model.Tables[$name] = @{ Name = $name; Columns = (New-Object System.Collections.Generic.List[object]); ColumnMap = (New-OraSchemaMap); Constraints = (New-Object System.Collections.Generic.List[object]) }
    }
    $viewColumns = New-OraSchemaMap
    foreach ($r in $Rows.Columns) {
        $t = [string]$r[0]; $c = [string]$r[1]
        if (-not $model.Tables.ContainsKey($t)) {
            if (-not $viewColumns.ContainsKey($t)) { $viewColumns[$t] = New-Object System.Collections.Generic.List[string] }
            $viewColumns[$t].Add($c)
            continue
        }
        $type = Get-OraSchemaColumnType -DataType (& $txt $r[2]) -Owner (& $txt $r[3]) -Length (& $txt $r[4]) -CharLength (& $txt $r[5]) -CharUsed (& $txt $r[6]) -Precision (& $txt $r[7]) -Scale (& $txt $r[8])
        $column = @{ Name = $c; Type = $type; TypeKey = (ConvertTo-OraSchemaTypeKey -Type $type); Default = (& $txt $r[10]).Trim(); NotNull = ((& $txt $r[9]) -eq 'N') }
        $model.Tables[$t].Columns.Add($column); $model.Tables[$t].ColumnMap[$c] = $column
    }

    $consCols = New-OraSchemaMap
    foreach ($r in $Rows.ConsColumns) {
        $k = [string]$r[0]
        if (-not $consCols.ContainsKey($k)) { $consCols[$k] = New-Object System.Collections.Generic.List[string] }
        $consCols[$k].Add([string]$r[1])
    }
    $refs = New-OraSchemaMap
    foreach ($r in $Rows.References) {
        $k = [string]$r[0]
        if (-not $refs.ContainsKey($k)) { $refs[$k] = @{ Owner = [string]$r[1]; Table = [string]$r[2]; Columns = (New-Object System.Collections.Generic.List[string]) } }
        $refs[$k].Columns.Add([string]$r[3])
    }
    foreach ($r in $Rows.Constraints) {
        $name = [string]$r[0]; $type = [string]$r[1]; $table = [string]$r[2]
        $cols = if ($consCols.ContainsKey($name)) { $consCols[$name] -join ',' } else { '' }
        $index = & $txt $r[6]
        if ($index) { $model.ConstraintIndexes[$index] = $true }
        $generated = (& $txt $r[5]) -eq 'GENERATED NAME'
        if ($type -eq 'R') {
            if (-not $refs.ContainsKey($name)) { continue }
            $ref = $refs[$name]
            $key = '{0}({1})->{2}.{3}({4})|{5}' -f $table, $cols, $ref.Owner, $ref.Table, ($ref.Columns -join ','), (& $txt $r[7])
            $model.ForeignKeys[$name] = @{ Name = $name; Table = $table; Key = $key; Generated = $generated; Enabled = ((& $txt $r[4]) -eq 'ENABLED'); RefOwner = $ref.Owner; RefTable = $ref.Table }
            continue
        }
        if (-not $model.Tables.ContainsKey($table)) { continue }
        $columnNotNull = $false
        if ($type -eq 'C') {
            $condition = (& $txt $r[3]).Trim()
            # El NOT NULL de una columna es un check para Oracle y ya se compara en la columna:
            # no cuenta como sobrante. Se conserva porque el repositorio puede declarar un
            # CHECK con ese mismo texto.
            $columnNotNull = ($condition -match '^"[^"]+"\s+IS\s+NOT\s+NULL$')
            $key = 'C:' + (ConvertTo-OraSchemaCompact -Text $condition)
        }
        else { $key = $type + ':' + $cols }
        $model.Tables[$table].Constraints.Add(@{ Name = $name; Key = $key; Generated = $generated; Enabled = ((& $txt $r[4]) -eq 'ENABLED'); ColumnNotNull = $columnNotNull; Index = $index })
    }

    $exprs = New-OraSchemaMap
    foreach ($r in $Rows.IndExprs) { $exprs[([string]$r[0] + '|' + [string]$r[1])] = (& $txt $r[2]) }
    $indCols = New-OraSchemaMap
    foreach ($r in $Rows.IndColumns) {
        $k = [string]$r[0]
        if (-not $indCols.ContainsKey($k)) { $indCols[$k] = New-Object System.Collections.Generic.List[string] }
        $e = $k + '|' + [string]$r[1]
        $item = Remove-OraSchemaOwner -Schema $Schema -Text (ConvertTo-OraSchemaNormal -Mode Expr -Text $(if ($exprs.ContainsKey($e)) { $exprs[$e] } else { '"' + [string]$r[2] + '"' }))
        if ((& $txt $r[3]) -eq 'DESC') { $item += 'DESC' }
        $indCols[$k].Add($item)
    }
    foreach ($r in $Rows.Indexes) {
        $name = [string]$r[0]; $table = [string]$r[1]
        $unique = if ((& $txt $r[3]) -match 'BITMAP') { 'BITMAP' } else { [string]$r[2] }
        $cols = if ($indCols.ContainsKey($name)) { $indCols[$name] -join ',' } else { '' }
        $model.Indexes[$name] = @{ Name = $name; Table = $table; Key = "$unique|$table|$cols" }
    }

    foreach ($r in $Rows.Sequences) {
        $model.Sequences[[string]$r[0]] = @{ Name = [string]$r[0]; Attributes = [ordered]@{
                'MINVALUE' = (& $txt $r[1]); 'MAXVALUE' = (& $txt $r[2]); 'INCREMENT BY' = (& $txt $r[3])
                'CYCLE' = (& $txt $r[4]); 'ORDER' = (& $txt $r[5]); 'CACHE' = (& $txt $r[6])
            }
        }
    }
    foreach ($r in $Rows.Views) {
        $name = [string]$r[0]
        $cols = if ($viewColumns.ContainsKey($name)) { $viewColumns[$name] -join ',' } else { '' }
        $model.Views[$name] = @{ Name = $name; Columns = $cols; Text = (ConvertTo-OraSchemaViewText -Text (& $txt $r[1])) }
    }
    foreach ($r in $Rows.Synonyms) {
        $target = (& $txt $r[1]) + '.' + (& $txt $r[2])
        if (& $txt $r[3]) { $target += '@' + (& $txt $r[3]) }
        $model.Synonyms[[string]$r[0]] = @{ Name = [string]$r[0]; Target = $target }
    }
    foreach ($r in $Rows.Triggers) { $model.TriggerStatus[[string]$r[0]] = @{ Enabled = ((& $txt $r[1]) -eq 'ENABLED') } }
    foreach ($r in $Rows.Comments) {
        $target = [string]$r[0]
        if (& $txt $r[1]) { $target += '.' + [string]$r[1] }
        $model.Comments[$target] = @{ Target = $target; Text = (& $txt $r[2]) }
    }
    foreach ($key in $Rows.Source.Keys) {
        $kind, $name = $key -split '\|', 2
        $model.Code[$key] = @{ Kind = $kind; Name = $name; Body = (Get-OraSchemaSourceBody -Text $Rows.Source[$key] -Stored) }
    }
    foreach ($r in $Rows.Objects) {
        $kind = [string]$r[0]; $name = [string]$r[1]
        if ($script:OraSchemaCodeKinds -contains $kind) {
            $key = "$kind|$name"
            # Un objeto sin fuente legible (por ejemplo, creado con errores) existe igual.
            if (-not $model.Code.ContainsKey($key)) { $model.Code[$key] = @{ Kind = $kind; Name = $name; Body = '' } }
        }
        if ((& $txt $r[2]) -ne 'VALID') { $model.Invalid["$kind|$name"] = $true }
    }
    return $model
}

# ─── la comparación: de dos modelos a un plan ───────────────────────────────────────

function Compare-OraSchemaModel {
    <#
    .SYNOPSIS
        Compara el modelo del repositorio con el del servidor y devuelve el plan.
    .DESCRIPTION
        Steps   lo que se va a ejecutar, en orden, con su SQL exacto.
        Manual  diferencias que la herramienta no resuelve sola (bloquean -Apply).
        Extra   lo que está en el servidor y no en el repositorio, cuando no se borra (-KeepExtra).

        Lo que está en el servidor y no en el repositorio se borra: es lo que hace declarativo
        al repositorio, y es lo que hacen sqlpackage (DropObjectsNotInSource) y pgschema. Con
        -KeepExtra solo se informa. Los borrados van primero, de lo dependiente a lo básico
        (fases 1 a 9); después las creaciones y los cambios (fases 10 a 170).
        Un paso que borra una tabla o una columna lleva Data, para que quien tiene conexión
        compruebe si hay datos (Get-OraSchemaDataLoss).
    #>
    param([Parameter(Mandatory)][hashtable]$Desired, [Parameter(Mandatory)][hashtable]$Actual, [Parameter(Mandatory)][string]$Schema, [switch]$KeepExtra)

    $steps  = New-Object System.Collections.Generic.List[object]
    $manual = New-Object System.Collections.Generic.List[string]
    $extra  = New-Object System.Collections.Generic.List[string]
    $add = {
        param([int]$phase, [string]$kind, [string]$name, [string]$action, [string]$sql, [string]$risk, [string]$detail, $data)
        $steps.Add([pscustomobject]@{ Phase = $phase; Kind = $kind; Name = $name; Action = $action; Sql = $sql; Risk = $risk; Detail = $detail; Data = $data })
    }
    $drop = {
        param([int]$phase, [string]$kind, [string]$name, [string]$sql, [string]$risk, [string]$label, $data)
        if ($KeepExtra) { $extra.Add($label) } else { & $add $phase $kind $name 'borrar' $sql $risk '' $data }
    }
    # El índice de una llave primaria o única se va con ella, salvo que el repositorio lo declare.
    $indexClause = {
        param($constraint)
        if ($constraint.Key -notmatch '^[PU]:' -or -not $constraint.Index) { return '' }
        if ($Desired.Indexes.ContainsKey($constraint.Index)) { return ' KEEP INDEX' }
        return ' DROP INDEX'
    }
    $newTables = New-OraSchemaMap
    # Lo que pertenece a una tabla que se borra (índices, llaves foráneas) se va con ella.
    $droppedTables = New-OraSchemaMap
    if (-not $KeepExtra) { foreach ($name in $Actual.Tables.Keys) { if (-not $Desired.Tables.ContainsKey($name)) { $droppedTables[$name] = $true } } }
    $referencedTables = New-OraSchemaMap
    foreach ($fk in $Actual.ForeignKeys.Values) { if ($fk.RefOwner -eq $Schema -and $fk.RefTable) { $referencedTables[$fk.RefTable] = $true } }

    foreach ($name in $Desired.Sequences.Keys) {
        $d = $Desired.Sequences[$name]
        if (-not $Actual.Sequences.ContainsKey($name)) { & $add 20 'SEQUENCE' $name 'crear' $d.Sql; continue }
        $a = $Actual.Sequences[$name].Attributes
        $changes = @(foreach ($k in $d.Attributes.Keys) {
                if ($d.Attributes[$k] -eq $a[$k]) { continue }
                switch ($k) {
                    'CACHE' { if ($d.Attributes[$k] -eq '0') { 'NOCACHE' } else { "CACHE $($d.Attributes[$k])" } }
                    'CYCLE' { if ($d.Attributes[$k] -eq 'Y') { 'CYCLE' } else { 'NOCYCLE' } }
                    'ORDER' { if ($d.Attributes[$k] -eq 'Y') { 'ORDER' } else { 'NOORDER' } }
                    default { "$k $($d.Attributes[$k])" }
                }
            })
        if ($changes.Count -gt 0) { & $add 20 'SEQUENCE' $name 'modificar' ("ALTER SEQUENCE $(Get-OraSchemaQuoted $Schema $name) " + ($changes -join ' ')) }
    }
    foreach ($name in $Actual.Sequences.Keys) {
        if (-not $Desired.Sequences.ContainsKey($name)) { & $drop 8 'SEQUENCE' $name "DROP SEQUENCE $(Get-OraSchemaQuoted $Schema $name)" 'borra una secuencia' "secuencia $name" }
    }

    foreach ($name in $Desired.Tables.Keys) {
        $d = $Desired.Tables[$name]
        $q = Get-OraSchemaQuoted $Schema $name
        if (-not $Actual.Tables.ContainsKey($name)) {
            $newTables[$name] = $true
            & $add 30 'TABLE' $name 'crear' $d.Sql
            continue
        }
        $a = $Actual.Tables[$name]
        foreach ($col in $d.Columns) {
            if (-not $a.ColumnMap.ContainsKey($col.Name)) {
                $risk = if ($col.NotNull -and -not $col.HasDefault) { 'columna NOT NULL sin DEFAULT: falla si la tabla tiene filas' } else { '' }
                & $add 40 'COLUMN' "$name.$($col.Name)" 'agregar' "ALTER TABLE $q ADD ($($col.Text))" $risk
                continue
            }
            $ac = $a.ColumnMap[$col.Name]
            $pieces = @(); $risks = @(); $detail = @()
            if ($col.TypeKey -cne $ac.TypeKey) {
                $pieces += $col.Type; $detail += "$($ac.Type) -> $($col.Type)"
                $risks += 'cambia el tipo: Oracle lo rechaza si los datos no caben'
            }
            if ((ConvertTo-OraSchemaDefaultKey $col.Default) -cne (ConvertTo-OraSchemaDefaultKey $ac.Default)) {
                $pieces += if ($col.HasDefault) { "DEFAULT $($col.Default)" } else { 'DEFAULT NULL' }
                $detail += 'cambia el valor por omisión'
            }
            if ($col.NotNull -and -not $ac.NotNull) {
                $pieces += 'NOT NULL'; $detail += 'pasa a NOT NULL'
                $risks += 'pasa a NOT NULL: falla si hay filas con nulos'
            }
            elseif (-not $col.NotNull -and -not $col.InPrimaryKey -and $ac.NotNull) {
                $pieces += 'NULL'; $detail += 'pasa a admitir nulos'
            }
            if ($pieces.Count -gt 0) {
                & $add 40 'COLUMN' "$name.$($col.Name)" 'modificar' ("ALTER TABLE $q MODIFY (`"$($col.Name)`" " + ($pieces -join ' ') + ')') ($risks -join '; ') ($detail -join '; ')
            }
        }
        foreach ($ac in $a.Columns) {
            if ($d.ColumnMap.ContainsKey($ac.Name)) { continue }
            & $drop 7 'COLUMN' "$name.$($ac.Name)" "ALTER TABLE $q DROP COLUMN `"$($ac.Name)`"" 'borra una columna y sus datos' "columna $name.$($ac.Name)" @{ Table = $name; Column = $ac.Name }
        }

        $matched = New-OraSchemaMap
        foreach ($c in $d.Constraints) {
            $found = $null
            foreach ($ac in $a.Constraints) {
                if ($c.Name) { if ($ac.Name -ceq $c.Name) { $found = $ac; break } }
                elseif ($ac.Key -ceq $c.Key -and -not $matched.ContainsKey($ac.Name)) { $found = $ac; break }
            }
            $label = if ($c.Name) { $c.Name } else { "$($c.Kind) sin nombre" }
            if (-not $found) {
                & $add 50 'CONSTRAINT' "$name.$label" 'agregar' "ALTER TABLE $q ADD $($c.Text)" 'constraint nuevo: Oracle valida las filas existentes y falla si alguna no cumple'
                continue
            }
            $matched[$found.Name] = $true
            $cq = '"' + $found.Name + '"'
            if ($found.Key -cne $c.Key) {
                if ($found.Key -match '^[PU]:' -and $referencedTables.ContainsKey($name)) {
                    # Oracle no deja borrar una llave que otras tablas referencian; recrearlas es decisión de quien despliega.
                    $manual.Add("constraint $name.${label}: su definición cambió y hay llaves foráneas que referencian la tabla (se cambia con un script: DROP de esas llaves, DROP y ADD del constraint)")
                }
                else {
                    & $add 4 'CONSTRAINT' "$name.$($found.Name)" 'borrar' ("ALTER TABLE $q DROP CONSTRAINT $cq" + (& $indexClause $found)) 'borra un constraint para crearlo de nuevo con la definición del repositorio' 'cambió la definición'
                    & $add 50 'CONSTRAINT' "$name.$label" 'agregar' "ALTER TABLE $q ADD $($c.Text)" 'constraint nuevo: Oracle valida las filas existentes y falla si alguna no cumple'
                }
            }
            elseif ($found.Enabled -ne $c.Enabled) {
                if ($c.Enabled) { & $add 50 'CONSTRAINT' "$name.$($found.Name)" 'habilitar' "ALTER TABLE $q MODIFY CONSTRAINT $cq ENABLE" 'habilita un constraint: Oracle valida las filas existentes y falla si alguna no cumple' }
                else { & $add 50 'CONSTRAINT' "$name.$($found.Name)" 'deshabilitar' "ALTER TABLE $q MODIFY CONSTRAINT $cq DISABLE" }
            }
        }
        foreach ($ac in $a.Constraints) {
            if ($matched.ContainsKey($ac.Name) -or $ac.ColumnNotNull) { continue }
            & $drop 4 'CONSTRAINT' "$name.$($ac.Name)" ("ALTER TABLE $q DROP CONSTRAINT `"$($ac.Name)`"" + (& $indexClause $ac)) 'borra un constraint' "constraint $name.$($ac.Name)"
        }
    }
    foreach ($name in $Actual.Tables.Keys) {
        if ($Desired.Tables.ContainsKey($name)) { continue }
        # Sin PURGE: la tabla queda en la papelera de reciclaje de Oracle, si está activa.
        & $drop 8 'TABLE' $name "DROP TABLE $(Get-OraSchemaQuoted $Schema $name)" 'borra una tabla y sus datos' "tabla $name" @{ Table = $name }
    }

    foreach ($name in $Desired.Indexes.Keys) {
        $d = $Desired.Indexes[$name]
        if (-not $Actual.Indexes.ContainsKey($name)) {
            $risk = if ($newTables.ContainsKey($d.Table)) { '' } else { 'índice nuevo sobre una tabla existente: bloquea escrituras mientras se construye' }
            # Un índice sobre una expresión puede llamar a una función del mismo plan.
            $phase = if ($d.Key.Contains('(')) { 165 } else { 60 }
            & $add $phase 'INDEX' $name 'crear' $d.Sql $risk
        }
        elseif ($Actual.Indexes[$name].Key -cne $d.Key) {
            if ($Actual.ConstraintIndexes.ContainsKey($name)) {
                $manual.Add("índice ${name}: lo usa un constraint y su definición difiere de la del repositorio (se cambia con un script)")
            }
            else {
                & $add 4 'INDEX' $name 'borrar' "DROP INDEX $(Get-OraSchemaQuoted $Schema $name)" 'borra un índice para crearlo de nuevo con la definición del repositorio' 'cambió la definición'
                $phase = if ($d.Key.Contains('(')) { 165 } else { 60 }
                & $add $phase 'INDEX' $name 'crear' $d.Sql 'índice nuevo sobre una tabla existente: bloquea escrituras mientras se construye'
            }
        }
    }
    foreach ($name in $Actual.Indexes.Keys) {
        if ($Desired.Indexes.ContainsKey($name) -or $Actual.ConstraintIndexes.ContainsKey($name)) { continue }
        if ($droppedTables.ContainsKey($Actual.Indexes[$name].Table)) { continue }
        & $drop 4 'INDEX' $name "DROP INDEX $(Get-OraSchemaQuoted $Schema $name)" 'borra un índice' "índice $name"
    }

    $fkMatched = New-OraSchemaMap
    foreach ($id in $Desired.ForeignKeys.Keys) {
        $d = $Desired.ForeignKeys[$id]
        $found = $null
        if ($d.Name) { if ($Actual.ForeignKeys.ContainsKey($d.Name)) { $found = $Actual.ForeignKeys[$d.Name] } }
        else { foreach ($a in $Actual.ForeignKeys.Values) { if ($a.Key -ceq $d.Key -and -not $fkMatched.ContainsKey($a.Name)) { $found = $a; break } } }
        $label = if ($d.Name) { $d.Name } else { "$($d.Table) (sin nombre)" }
        if (-not $found) {
            $risk = if ($newTables.ContainsKey($d.Table)) { '' } else { 'llave foránea nueva: Oracle valida las filas existentes y falla si alguna no cumple' }
            & $add 70 'FOREIGN KEY' $label 'agregar' $d.Sql $risk
            continue
        }
        $fkMatched[$found.Name] = $true
        $fq = "ALTER TABLE $(Get-OraSchemaQuoted $Schema $found.Table)"
        if ($found.Key -cne $d.Key) {
            & $add 2 'FOREIGN KEY' $found.Name 'borrar' "$fq DROP CONSTRAINT `"$($found.Name)`"" 'borra una llave foránea para crearla de nuevo con la definición del repositorio' 'cambió la definición'
            & $add 70 'FOREIGN KEY' $label 'agregar' $d.Sql 'llave foránea nueva: Oracle valida las filas existentes y falla si alguna no cumple'
        }
        elseif ($found.Enabled -ne $d.Enabled) {
            if ($d.Enabled) { & $add 70 'FOREIGN KEY' $found.Name 'habilitar' "$fq MODIFY CONSTRAINT `"$($found.Name)`" ENABLE" 'habilita una llave foránea: Oracle valida las filas existentes y falla si alguna no cumple' }
            else { & $add 70 'FOREIGN KEY' $found.Name 'deshabilitar' "$fq MODIFY CONSTRAINT `"$($found.Name)`" DISABLE" }
        }
    }
    foreach ($a in $Actual.ForeignKeys.Values) {
        if ($fkMatched.ContainsKey($a.Name)) { continue }
        # La llave se va con su tabla, salvo que también se borre la tabla que referencia: esa
        # puede ir antes en el plan y Oracle no la deja borrar mientras la llave exista.
        $refDropped = $a.RefOwner -eq $Schema -and $a.RefTable -and $a.RefTable -ne $a.Table -and $droppedTables.ContainsKey($a.RefTable)
        if ($droppedTables.ContainsKey($a.Table) -and -not $refDropped) { continue }
        & $drop 2 'FOREIGN KEY' $a.Name "ALTER TABLE $(Get-OraSchemaQuoted $Schema $a.Table) DROP CONSTRAINT `"$($a.Name)`"" 'borra una llave foránea' "llave foránea $($a.Table).$($a.Name)"
    }

    foreach ($target in $Desired.Comments.Keys) {
        $d = $Desired.Comments[$target]
        # Para Oracle un comentario vacío es no tener comentario.
        $current = if ($Actual.Comments.ContainsKey($target)) { $Actual.Comments[$target].Text } else { '' }
        if ($current -cne $d.Text) { & $add 80 'COMMENT' $target 'comentar' $d.Sql }
    }
    # Un comentario que el repositorio ya no declara se vacía, que para Oracle es quitarlo.
    foreach ($target in $Actual.Comments.Keys) {
        if ($Desired.Comments.ContainsKey($target)) { continue }
        $table, $column = $target -split '\.', 2
        $isView = $Desired.Views.ContainsKey($table)
        if (-not $isView -and -not $Desired.Tables.ContainsKey($table)) { continue }
        if ($column -and -not $isView -and -not $Desired.Tables[$table].ColumnMap.ContainsKey($column)) { continue }
        $sql = if ($column) { "COMMENT ON COLUMN $(Get-OraSchemaQuoted $Schema $table).`"$column`" IS ''" } else { "COMMENT ON TABLE $(Get-OraSchemaQuoted $Schema $table) IS ''" }
        & $drop 80 'COMMENT' $target $sql '' "comentario $target"
    }

    foreach ($name in $Desired.Synonyms.Keys) {
        $d = $Desired.Synonyms[$name]
        if (-not $Actual.Synonyms.ContainsKey($name)) { & $add 90 'SYNONYM' $name 'crear' $d.Sql }
        elseif ($Actual.Synonyms[$name].Target -cne $d.Target) { & $add 90 'SYNONYM' $name 'reemplazar' $d.Sql '' "$($Actual.Synonyms[$name].Target) -> $($d.Target)" }
    }
    foreach ($name in $Actual.Synonyms.Keys) {
        if (-not $Desired.Synonyms.ContainsKey($name)) { & $drop 3 'SYNONYM' $name "DROP SYNONYM $(Get-OraSchemaQuoted $Schema $name)" 'borra un sinónimo' "sinónimo $name" }
    }

    foreach ($name in $Desired.Views.Keys) {
        $d = $Desired.Views[$name]
        if (-not $Actual.Views.ContainsKey($name)) { & $add 135 'VIEW' $name 'crear' $d.Sql; continue }
        $a = $Actual.Views[$name]
        if ($a.Text -cne $d.Text) { & $add 135 'VIEW' $name 'reemplazar' $d.Sql '' (Get-OraSchemaTextChange -Old $a.Text -New $d.Text) }
        elseif ($d.Columns -and $a.Columns -cne $d.Columns) { & $add 135 'VIEW' $name 'reemplazar' $d.Sql '' 'cambia la lista de columnas' }
    }
    foreach ($name in $Actual.Views.Keys) {
        if (-not $Desired.Views.ContainsKey($name)) { & $drop 3 'VIEW' $name "DROP VIEW $(Get-OraSchemaQuoted $Schema $name)" 'borra una vista' "vista $name" }
    }

    $phaseOf = @{ 'TYPE' = 10; 'PACKAGE' = 110; 'FUNCTION' = 120; 'PROCEDURE' = 130; 'PACKAGE BODY' = 140; 'TYPE BODY' = 150; 'TRIGGER' = 160 }
    $touchedTriggers = New-OraSchemaMap
    foreach ($key in $Desired.Code.Keys) {
        $d = $Desired.Code[$key]
        if (-not $Actual.Code.ContainsKey($key)) {
            & $add $phaseOf[$d.Kind] $d.Kind $d.Name 'crear' $d.Sql
            if ($d.Kind -eq 'TRIGGER') { $touchedTriggers[$d.Name] = $true }
            continue
        }
        $a = $Actual.Code[$key]
        if ($a.Body -ceq $d.Body) { continue }
        $risk = if ($d.Kind -eq 'TYPE') { 'reemplaza un tipo: Oracle lo rechaza si hay tablas u otros tipos que dependen de él' } else { '' }
        if ($d.Kind -eq 'TRIGGER' -and $Actual.TriggerStatus.ContainsKey($d.Name) -and -not $Actual.TriggerStatus[$d.Name].Enabled -and
            -not ($Desired.TriggerStatus.ContainsKey($d.Name) -and -not $Desired.TriggerStatus[$d.Name].Enabled)) {
            $risk = 'el trigger está deshabilitado en el servidor y el repositorio no lo declara así: al reemplazarlo queda habilitado'
        }
        $detail = if ($null -eq $a.Body) { 'no se pudo leer la fuente del servidor' } else { Get-OraSchemaTextChange -Old $a.Body -New $d.Body }
        & $add $phaseOf[$d.Kind] $d.Kind $d.Name 'reemplazar' $d.Sql $risk $detail
        if ($d.Kind -eq 'TRIGGER') { $touchedTriggers[$d.Name] = $true }
    }
    $dropPhase = @{ 'TRIGGER' = 1; 'PACKAGE BODY' = 5; 'TYPE BODY' = 5; 'PACKAGE' = 6; 'FUNCTION' = 6; 'PROCEDURE' = 6; 'TYPE' = 9 }
    foreach ($key in $Actual.Code.Keys) {
        if ($Desired.Code.ContainsKey($key)) { continue }
        $a = $Actual.Code[$key]
        $label = $a.Kind.ToLowerInvariant() + ' ' + $a.Name
        if (-not $KeepExtra -and $a.Kind -match ' BODY$') {
            # El cuerpo se va con su especificación: un DROP aparte fallaría.
            $spec = ($a.Kind -replace ' BODY$', '') + '|' + $a.Name
            if ($Actual.Code.ContainsKey($spec) -and -not $Desired.Code.ContainsKey($spec)) { continue }
        }
        & $drop $dropPhase[$a.Kind] $a.Kind $a.Name "DROP $($a.Kind) $(Get-OraSchemaQuoted $Schema $a.Name)" "borra un objeto de código ($label)" $label
    }

    # CREATE OR REPLACE TRIGGER deja el trigger habilitado: si el repositorio lo declara
    # deshabilitado hay que repetir el ALTER después de crearlo o reemplazarlo.
    # Un trigger sin ALTER TRIGGER en su archivo se declara habilitado, que es como lo deja
    # su CREATE: así un trigger deshabilitado por fuera no pasa por "sin cambios".
    $triggers = New-OraSchemaMap
    foreach ($key in $Desired.Code.Keys) { if ($Desired.Code[$key].Kind -eq 'TRIGGER') { $triggers[$Desired.Code[$key].Name] = $true } }
    foreach ($name in $Desired.TriggerStatus.Keys) { $triggers[$name] = $true }
    foreach ($name in $triggers.Keys) {
        $declared = $Desired.TriggerStatus.ContainsKey($name)
        $enabled = if ($declared) { $Desired.TriggerStatus[$name].Enabled } else { $true }
        $word = if ($enabled) { 'habilitar' } else { 'deshabilitar' }
        $sql = if ($declared) { $Desired.TriggerStatus[$name].Sql } else { "ALTER TRIGGER $(Get-OraSchemaQuoted $Schema $name) ENABLE" }
        if ($touchedTriggers.ContainsKey($name)) { if (-not $enabled) { & $add 170 'TRIGGER' $name $word $sql } }
        elseif ($Actual.TriggerStatus.ContainsKey($name) -and $Actual.TriggerStatus[$name].Enabled -ne $enabled) { & $add 170 'TRIGGER' $name $word $sql }
    }

    $ordered = @($steps | Sort-Object Phase, Name)
    return @{ Steps = $ordered; Manual = @($manual | Sort-Object); Extra = @($extra | Sort-Object) }
}

function Show-OraSchemaPlan {
    <#
    .SYNOPSIS
        Muestra el plan: es el mismo texto para -Plan y para -Apply.
    #>
    param([Parameter(Mandatory)][hashtable]$Plan, [int]$ExtraLimit = 15)

    foreach ($s in $Plan.Steps) {
        $line = '  {0,-12} {1,-12} {2}' -f $s.Action, $s.Kind.ToLowerInvariant(), $s.Name
        if ($s.Detail) { $line += "  ($($s.Detail))" }
        Write-Host $line
        # Del código se muestra dónde cambia; el SQL completo es el archivo. Del resto, la sentencia exacta.
        if ($s.Action -eq 'borrar' -or $s.Phase -ge 40 -and $s.Phase -le 90 -or $s.Kind -eq 'SEQUENCE' -or $s.Phase -eq 170) {
            Write-Host ('      ' + ($s.Sql -replace '\s+', ' ')) -ForegroundColor DarkGray
        }
    }
    $risky = @($Plan.Steps | Where-Object { $_.Risk })
    if ($risky.Count -gt 0) {
        Write-Host ''
        Write-Host "  Pasos de riesgo ($($risky.Count)). No se bloquean: revíselos antes de aplicar." -ForegroundColor Yellow
        foreach ($s in $risky) { Write-Host "    $($s.Kind.ToLowerInvariant()) $($s.Name): $($s.Risk)" -ForegroundColor Yellow }
    }
    if ($Plan.Manual.Count -gt 0) {
        Write-Host ''
        Write-Host "  Diferencias que requieren un script manual ($($Plan.Manual.Count)). Impiden aplicar:" -ForegroundColor Red
        foreach ($m in $Plan.Manual) { Write-Host "    ✗ $m" -ForegroundColor Red }
    }
    if ($Plan.DataLoss -and $Plan.DataLoss.Count -gt 0) {
        Write-Host ''
        $effect = if ($Plan.BlockDataLoss) { 'Impiden aplicar (block_on_data_loss: true):' } else { 'Se aplican (block_on_data_loss: false):' }
        Write-Host "  PÉRDIDA DE DATOS ($($Plan.DataLoss.Count)). $effect" -ForegroundColor Red
        foreach ($m in $Plan.DataLoss) { Write-Host "    ✗ $m" -ForegroundColor Red }
    }
    if ($Plan.Extra.Count -gt 0) {
        Write-Host ''
        Write-Host "  En el servidor y no en el repositorio ($($Plan.Extra.Count)). No se borran (drop_objects_not_in_source: false):" -ForegroundColor DarkGray
        $Plan.Extra | Select-Object -First $ExtraLimit | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
        if ($Plan.Extra.Count -gt $ExtraLimit) { Write-Host "    ... y $($Plan.Extra.Count - $ExtraLimit) más" -ForegroundColor DarkGray }
    }
    if ($Plan.Steps.Count -gt 0) {
        Write-Host ''
        $summary = ($Plan.Steps | Group-Object Action | Sort-Object Name | ForEach-Object { "$($_.Count) $($_.Name)" }) -join ', '
        Write-Host "  Plan: $($Plan.Steps.Count) paso(s): $summary" -ForegroundColor Yellow
    }
}

# ─── configuración y destino ────────────────────────────────────────────────────────

function Read-OraSchemaConfig {
    <#
    .SYNOPSIS
        Lee y valida oraschema.yaml (qué esquemas se despliegan y desde qué carpeta).
    #>
    [CmdletBinding()]
    param([string]$Path = (Join-Path '.' 'oraschema.yaml'))

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "No se encontró '$Path'. Invoke-OraSchema se ejecuta desde la carpeta de la base (code/db). Para crearlo: Invoke-OraSchema -Init"
    }
    if (-not (Get-Command -Name ConvertFrom-Yaml -ErrorAction SilentlyContinue)) {
        try { Import-Module powershell-yaml -ErrorAction Stop | Out-Null }
        catch { throw "Falta el módulo 'powershell-yaml'. Instale con: Install-Module powershell-yaml -Scope CurrentUser -Force" }
    }
    $config = ConvertFrom-Yaml (Get-Content -LiteralPath $Path -Raw)
    if (-not $config -or -not $config.schemas -or @($config.schemas).Count -eq 0) {
        throw "'$Path' no tiene la lista 'schemas'."
    }
    foreach ($s in $config.schemas) {
        if (-not $s.name) { throw "Cada esquema en '$Path' debe tener 'name'." }
        if ("$($s.name)" -notmatch '^[A-Za-z][A-Za-z0-9_$#]*$') { throw "El nombre de esquema '$($s.name)' en '$Path' no es válido." }
        $s.name = "$($s.name)".ToUpperInvariant()
        if (-not $s.path) { throw "El esquema '$($s.name)' en '$Path' no tiene 'path' (la carpeta con sus archivos)." }
        if (-not (Test-Path -LiteralPath $s.path -PathType Container)) { throw "El esquema '$($s.name)' apunta a la carpeta '$($s.path)', que no existe." }
    }
    # Igual que la plantilla de sqlpackage: se borra lo que no está en el repositorio, y se
    # detiene si ese borrado pierde datos. Las dos se pueden apagar, a sabiendas.
    foreach ($key in 'drop_objects_not_in_source', 'block_on_data_loss') {
        if ($null -eq $config[$key]) { $config[$key] = $true }
        if ($config[$key] -isnot [bool]) { throw "'$key' en '$Path' es true o false." }
    }
    if ($null -eq $config.lock_timeout) { $config.lock_timeout = 30 }
    if ("$($config.lock_timeout)" -notmatch '^\d+$') { throw "'lock_timeout' en '$Path' son segundos: un número entero." }
    return $config
}

function Resolve-OraSchemaTarget {
    <#
    .SYNOPSIS
        Arma el destino a partir del env file: a qué instancia se despliega y con quién.
    #>
    param([Parameter(Mandatory)][hashtable]$EnvVars, [Parameter(Mandatory)][string]$EnvFile)

    # El esquema es identidad del proyecto: si viniera del env file, un archivo equivocado
    # desplegaría el repositorio sobre otro esquema (ADR 0011).
    if ($EnvVars.ContainsKey('ORASCHEMA')) {
        throw "'$EnvFile' define ORASCHEMA. El esquema es identidad del proyecto y va en oraschema.yaml; quite esa clave."
    }
    foreach ($key in 'ORAHOST', 'ORASERVICE', 'ORAUSER', 'ORAPASSWORD') {
        if (-not $EnvVars[$key]) { throw "'$EnvFile' no define $key. Vea .env.example." }
    }
    $port = if ($EnvVars['ORAPORT']) { $EnvVars['ORAPORT'] } else { '1521' }
    if ($port -notmatch '^\d+$') { throw "ORAPORT en '$EnvFile' debe ser un número." }
    return @{
        Host = $EnvVars['ORAHOST']; Port = [int]$port; Service = $EnvVars['ORASERVICE']
        User = $EnvVars['ORAUSER']; Password = $EnvVars['ORAPASSWORD']
        Label = "$($EnvVars['ORAHOST']):$port/$($EnvVars['ORASERVICE'])"
    }
}

function Hide-OraSchemaSecret {
    [OutputType([string])]
    param([AllowEmptyString()][string]$Text, [AllowEmptyString()][string]$Secret)
    if (-not $Secret) { return $Text }
    return [regex]::Replace($Text, [regex]::Escape($Secret), '***', 'IgnoreCase')
}

# ─── entrada y salida: driver, conexión, lectura y ejecución ────────────────────────

function Initialize-OraSchemaDriver {
    <#
    .SYNOPSIS
        Carga el driver ODP.NET administrado; la primera vez lo descarga y verifica su hash.
    .DESCRIPTION
        MACSS_ORACLE_DRIVER apunta a un Oracle.ManagedDataAccess.dll ya presente en la
        máquina (un runner sin salida a internet).
    #>
    [CmdletBinding()]
    param()

    if ('Oracle.ManagedDataAccess.Client.OracleConnection' -as [type]) { return }
    if ($PSVersionTable.PSVersion.Major -lt 7 -or [System.Environment]::Version.Major -lt 8) {
        throw 'Invoke-OraSchema necesita PowerShell 7.4 o superior (pwsh): el driver de Oracle es para .NET 8 en adelante.'
    }
    $dll = $env:MACSS_ORACLE_DRIVER
    if ($dll) {
        if (-not (Test-Path -LiteralPath $dll)) { throw "MACSS_ORACLE_DRIVER apunta a '$dll', que no existe." }
    }
    else {
        $base = [System.Environment]::GetFolderPath('LocalApplicationData')
        if (-not $base) { $base = [System.IO.Path]::GetTempPath() }
        $dir = Join-Path (Join-Path (Join-Path $base 'macss-devops') 'oracle-driver') $script:OraSchemaDriverVersion
        $dll = Join-Path $dir 'Oracle.ManagedDataAccess.dll'
        if (-not (Test-Path -LiteralPath $dll)) { Save-OraSchemaDriver -Destination $dir }
    }
    Add-Type -Path $dll
}

function Save-OraSchemaDriver {
    param([Parameter(Mandatory)][string]$Destination)

    $id = $script:OraSchemaDriverPackage.ToLowerInvariant()
    $url = "https://api.nuget.org/v3-flatcontainer/$id/$($script:OraSchemaDriverVersion)/$id.$($script:OraSchemaDriverVersion).nupkg"
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("oraschema-" + [guid]::NewGuid().ToString('N') + '.nupkg')
    Write-Host "  Descargando el driver de Oracle ($($script:OraSchemaDriverPackage) $($script:OraSchemaDriverVersion))..." -ForegroundColor DarkGray
    try {
        try { Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing }
        catch { throw "No se pudo descargar el driver de Oracle desde nuget.org: $($_.Exception.Message). En una máquina sin salida a internet, defina MACSS_ORACLE_DRIVER con la ruta de Oracle.ManagedDataAccess.dll." }
        $hash = (Get-FileHash -LiteralPath $tmp -Algorithm SHA512).Hash.ToLowerInvariant()
        if ($hash -ne $script:OraSchemaDriverSha512) {
            throw "El driver descargado no coincide con el hash fijado para la versión $($script:OraSchemaDriverVersion). No se usa."
        }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [System.IO.Compression.ZipFile]::OpenRead($tmp)
        try {
            $entry = $zip.Entries | Where-Object { $_.FullName -eq 'lib/net8.0/Oracle.ManagedDataAccess.dll' }
            if (-not $entry) { throw 'El paquete del driver no trae lib/net8.0/Oracle.ManagedDataAccess.dll.' }
            New-Item -ItemType Directory -Path $Destination -Force | Out-Null
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, (Join-Path $Destination 'Oracle.ManagedDataAccess.dll'), $true)
        }
        finally { $zip.Dispose() }
    }
    finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}

function Open-OraSchemaConnection {
    param([Parameter(Mandatory)][hashtable]$Target, [int]$LockTimeout = 30)

    $b = New-Object System.Data.Common.DbConnectionStringBuilder
    $b['User Id'] = $Target.User
    $b['Password'] = $Target.Password
    # 'localhost' puede resolver primero a IPv6 (::1), donde un Oracle en contenedor no
    # responde, y el driver no reintenta por IPv4: espera hasta agotar el tiempo.
    $hostName = if ($Target.Host -eq 'localhost') { '127.0.0.1' } else { $Target.Host }
    $b['Data Source'] = "//${hostName}:$($Target.Port)/$($Target.Service)"
    $cn = New-Object Oracle.ManagedDataAccess.Client.OracleConnection($b.ConnectionString)
    try { $cn.Open() }
    catch {
        $cn.Dispose()
        throw "No se pudo conectar a '$($Target.Label)' como '$($Target.User)': $(Hide-OraSchemaSecret -Text $_.Exception.GetBaseException().Message -Secret $Target.Password)"
    }
    # Un DDL que encuentra el objeto en uso espera este tiempo en vez de fallar al instante.
    try { Invoke-OraSchemaNonQuery -Connection $cn -Sql "ALTER SESSION SET DDL_LOCK_TIMEOUT = $LockTimeout" }
    catch { $cn.Dispose(); throw }
    return $cn
}

function Add-OraSchemaParameter {
    # Por nombre y con el valor: las sobrecargas de Parameters.Add son ambiguas desde PowerShell.
    param($Command, [string]$Name, $Value)
    $p = $Command.CreateParameter()
    $p.ParameterName = $Name
    $p.Value = $Value
    [void]$Command.Parameters.Add($p)
}

function Invoke-OraSchemaQuery {
    <#
    .SYNOPSIS
        Ejecuta una consulta y devuelve sus filas como arreglos de valores.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Sql, [string]$Schema)

    $cmd = $Connection.CreateCommand()
    try {
        $cmd.CommandText = $Sql
        $cmd.BindByName = $true
        # Las columnas LONG (valor por omisión, condición de un check, texto de una vista) se leen completas.
        $cmd.InitialLONGFetchSize = -1
        $cmd.FetchSize = 4MB
        if ($Sql -match ':o\b') { Add-OraSchemaParameter -Command $cmd -Name 'o' -Value $Schema }
        $reader = $cmd.ExecuteReader()
        $rows = New-Object 'System.Collections.Generic.List[object[]]'
        $n = $reader.FieldCount
        while ($reader.Read()) {
            $row = New-Object object[] $n
            [void]$reader.GetValues($row)
            $rows.Add($row)
        }
        $reader.Dispose()
        return , $rows
    }
    finally { $cmd.Dispose() }
}

function Invoke-OraSchemaNonQuery {
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Sql)
    $cmd = $Connection.CreateCommand()
    try {
        $cmd.CommandText = $Sql
        [void]$cmd.ExecuteNonQuery()
    }
    finally { $cmd.Dispose() }
}

function Read-OraSchemaCatalog {
    <#
    .SYNOPSIS
        Lee del diccionario de Oracle el estado actual de un esquema, al modelo.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Schema)

    $queries = Get-OraSchemaCatalogQuery -Version $Connection.ServerVersion
    $rows = @{}
    foreach ($name in $queries.Keys) {
        if ($name -in 'Source', 'Fingerprint') { continue }
        $rows[$name] = Invoke-OraSchemaQuery -Connection $Connection -Sql $queries[$name] -Schema $Schema
    }
    # La fuente son cientos de miles de líneas: se arma por objeto mientras se lee.
    $source = New-OraSchemaMap
    $cmd = $Connection.CreateCommand()
    try {
        $cmd.CommandText = $queries.Source
        $cmd.BindByName = $true
        $cmd.FetchSize = 8MB
        Add-OraSchemaParameter -Command $cmd -Name 'o' -Value $Schema
        $reader = $cmd.ExecuteReader()
        $sb = New-Object System.Text.StringBuilder
        $key = $null
        while ($reader.Read()) {
            $k = $reader.GetString(0) + '|' + $reader.GetString(1)
            if ($k -cne $key) {
                if ($null -ne $key) { $source[$key] = $sb.ToString() }
                $key = $k
                [void]$sb.Clear()
            }
            if (-not $reader.IsDBNull(2)) { [void]$sb.Append($reader.GetString(2)) }
        }
        if ($null -ne $key) { $source[$key] = $sb.ToString() }
        $reader.Dispose()
    }
    finally { $cmd.Dispose() }
    $rows.Source = $source
    return ConvertTo-OraSchemaActual -Rows $rows -Schema $Schema
}

function Get-OraSchemaDataLoss {
    <#
    .SYNOPSIS
        De los pasos que borran una tabla o una columna, cuáles perderían datos.
    .DESCRIPTION
        Una tabla pierde datos si tiene al menos una fila; una columna, si tiene al menos un
        valor no nulo. Es el equivalente de BlockOnPossibleDataLoss de sqlpackage. Solo lee.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Schema, [object[]]$Steps = @())

    $found = New-Object System.Collections.Generic.List[string]
    foreach ($s in $Steps) {
        if ($s.Action -ne 'borrar' -or -not $s.Data) { continue }
        $q = Get-OraSchemaQuoted $Schema $s.Data.Table
        if ($s.Data.Column) {
            $rows = Invoke-OraSchemaQuery -Connection $Connection -Sql "select 1 from $q where `"$($s.Data.Column)`" is not null and rownum = 1"
            if ($rows.Count -gt 0) { $found.Add("columna $($s.Name): tiene valores") }
        }
        else {
            $rows = Invoke-OraSchemaQuery -Connection $Connection -Sql "select 1 from $q where rownum = 1"
            if ($rows.Count -gt 0) { $found.Add("tabla $($s.Name): tiene filas") }
        }
    }
    return , $found.ToArray()
}

function Get-OraSchemaFingerprint {
    # Cambia si alguien crea, borra o modifica un objeto del esquema.
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Schema)
    $rows = Invoke-OraSchemaQuery -Connection $Connection -Sql (Get-OraSchemaCatalogQuery).Fingerprint -Schema $Schema
    return [string]$rows[0][0]
}

function Invoke-OraSchemaPlan {
    <#
    .SYNOPSIS
        Ejecuta los pasos del plan, uno por sentencia y en orden.
    .DESCRIPTION
        En Oracle cada DDL confirma solo: no hay una transacción que deshaga lo anterior.
        Si un paso falla se dice cuántos quedaron aplicados; repetir la orden retoma desde ahí.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Schema, [Parameter(Mandatory)][object[]]$Steps)

    Invoke-OraSchemaNonQuery -Connection $Connection -Sql ('ALTER SESSION SET CURRENT_SCHEMA = "{0}"' -f $Schema)
    $failure = "Falló un paso ({0} {1} {2}): {3}`nPasos ya aplicados: {4} de $($Steps.Count). Oracle confirma cada DDL: lo aplicado no se deshace. Revise con -Plan."
    $done = 0
    # Las vistas se ordenan por nombre, no por dependencia: la que falla (porque depende de
    # otra del mismo plan) se reintenta cuando terminan las demás vistas.
    $deferred = New-Object System.Collections.Generic.List[object]
    $i = 0
    while ($true) {
        $s = if ($i -lt $Steps.Count) { $Steps[$i] } else { $null }
        if (($null -eq $s -or $s.Kind -ne 'VIEW') -and $deferred.Count -gt 0) {
            $progress = $true
            while ($deferred.Count -gt 0 -and $progress) {
                $progress = $false
                foreach ($d in $deferred.ToArray()) {
                    try { Invoke-OraSchemaNonQuery -Connection $Connection -Sql $d.Step.Sql }
                    catch { $d.Error = $_.Exception.GetBaseException().Message.Trim(); continue }
                    [void]$deferred.Remove($d)
                    $done++; $progress = $true
                    Write-Host ('  ✓ {0} {1} {2}' -f $d.Step.Action, $d.Step.Kind.ToLowerInvariant(), $d.Step.Name) -ForegroundColor Green
                }
            }
            if ($deferred.Count -gt 0) {
                $d = $deferred[0]
                throw ($failure -f $d.Step.Action, $d.Step.Kind.ToLowerInvariant(), $d.Step.Name, $d.Error, $done)
            }
        }
        if ($null -eq $s) { break }
        $i++
        try { Invoke-OraSchemaNonQuery -Connection $Connection -Sql $s.Sql }
        catch {
            $message = $_.Exception.GetBaseException().Message.Trim()
            if ($s.Kind -eq 'VIEW') { $deferred.Add(@{ Step = $s; Error = $message }); continue }
            throw ($failure -f $s.Action, $s.Kind.ToLowerInvariant(), $s.Name, $message, $done)
        }
        $done++
        Write-Host ('  ✓ {0} {1} {2}' -f $s.Action, $s.Kind.ToLowerInvariant(), $s.Name) -ForegroundColor Green
    }
}

function Test-OraSchemaPostApply {
    <#
    .SYNOPSIS
        Recompila lo inválido y devuelve los objetos que quedaron inválidos y antes no lo estaban.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$Schema, [Parameter(Mandatory)]$InvalidBefore, [object[]]$Steps = @())

    # Lo que este plan creó o reemplazó debe quedar válido aunque antes estuviera inválido:
    # Oracle crea el objeto con errores de compilación sin que el driver falle.
    $touched = New-OraSchemaMap
    foreach ($s in $Steps) { if ($s.Action -in 'crear', 'reemplazar' -and ($s.Kind -eq 'VIEW' -or $script:OraSchemaCodeKinds -contains $s.Kind)) { $touched["$($s.Kind)|$($s.Name)"] = $true } }

    $cmd = $Connection.CreateCommand()
    try {
        $cmd.CommandText = 'begin dbms_utility.compile_schema(schema => :o, compile_all => false); end;'
        $cmd.BindByName = $true
        Add-OraSchemaParameter -Command $cmd -Name 'o' -Value $Schema
        # Si no puede recompilar, el estado se lee igual a continuación; se avisa por qué.
        try { [void]$cmd.ExecuteNonQuery() }
        catch { Write-Host "  ! No se pudo recompilar el esquema: $($_.Exception.GetBaseException().Message.Trim())" -ForegroundColor Yellow }
    }
    finally { $cmd.Dispose() }

    $problems = @()
    $invalid = Invoke-OraSchemaQuery -Connection $Connection -Schema $Schema -Sql "select object_type, object_name from all_objects where owner = :o and status <> 'VALID' and object_type in ('VIEW','PACKAGE','PACKAGE BODY','PROCEDURE','FUNCTION','TRIGGER','TYPE','TYPE BODY') order by 1, 2"
    foreach ($r in $invalid) {
        $key = [string]$r[0] + '|' + [string]$r[1]
        if ($InvalidBefore.ContainsKey($key) -and -not $touched.ContainsKey($key)) { continue }
        $cmd = $Connection.CreateCommand()
        try {
            $cmd.CommandText = "select line || ': ' || text from all_errors where owner = :o and type = :t and name = :n and attribute = 'ERROR' order by sequence"
            $cmd.BindByName = $true
            Add-OraSchemaParameter -Command $cmd -Name 'o' -Value $Schema; Add-OraSchemaParameter -Command $cmd -Name 't' -Value ([string]$r[0]); Add-OraSchemaParameter -Command $cmd -Name 'n' -Value ([string]$r[1])
            $first = [string]$cmd.ExecuteScalar()
        }
        finally { $cmd.Dispose() }
        $problems += "$(([string]$r[0]).ToLowerInvariant()) $([string]$r[1]) quedó inválido. $(($first -replace '\s+', ' ').Trim())"
    }
    return $problems
}
