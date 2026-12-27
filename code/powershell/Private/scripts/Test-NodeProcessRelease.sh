#!/bin/bash
# Test-NodeProcessRelease.sh
# Sondeo de solo lectura: desde qué release corren los procesos vivos de una API (ADR 0027).
#
# Un healthcheck en verde no dice qué release responde. pm2 puede seguir corriendo un release
# viejo después de mover 'current' (guarda rutas resueltas, #110), y un proceso que el
# ecosystem nuevo ya no declara no se reinicia nunca. Lo que no engaña es el directorio de
# trabajo del proceso vivo: /proc/<pid>/cwd se resolvió cuando el proceso arrancó.
#
# El directorio no basta: un ecosystem con cwd en current y el script fijado a
# releases/<otro>/... corre el código de ese otro release. Por eso se informa también de qué
# release viene el script que ejecuta:
#   pm2      pm_exec_path, la ruta absoluta del script que pm2 arrancó
#   systemd  /proc/<pid>/exe si es un binario nativo de la app (como el de Publish-DartApi);
#            si no, el primer argumento de la línea de comando que no es una opción de node
#            (la unidad que escribe Manage-NodeProcess.sh es ExecStart=<node> <entrypoint>).
#            Si ese archivo no existe, el script no se pudo leer.
# Una ruta que pasa por 'current' se resuelve al sondear, no al arrancar: lo que la ata al
# arranque es el directorio, que ya se comprueba.
#
# Tampoco basta el script: las opciones con que arrancó el proceso pueden correr otro código.
# Se leen las del intérprete (en pm2, node_args e interpreter_args de pm2_env, porque en modo
# cluster pm2 reescribe la línea de comando; en systemd, la línea de comando del MainPID), las de
# NODE_OPTIONS del entorno con que arrancó el proceso (/proc/<pid>/environ) y los argumentos del
# script:
#   - con --eval, -e, --print, -p, -pe, --run, -i/--interactive, el script '-' (la entrada), o
#     un -r/--require/--import/--loader/--experimental-loader cuyo valor es una URL que no es
#     file: ni node: (data:, http:...), el código no sale de un archivo del release: el
#     arranque no se puede verificar y se informa la opción;
#   - cada argumento, y el valor de cada clave=valor (--require=..., config=...), se resuelve
#     como ruta: absoluta, o relativa al directorio del proceso, sin file://. Las que caen bajo
#     releases/, fuera del release del directorio, se informan. No se sigue la resolución de
#     módulos de node: un nombre suelto como 'dotenv/config' sale de node_modules del
#     directorio, que ya se comprueba.
# De las opciones y los argumentos nunca sale un valor: solo el nombre de la opción y rutas bajo
# releases/.
#
# Procesos de la app: en pm2, los que tienen su cwd o su script bajo la carpeta de la app; en
# systemd, el MainPID de la unidad <name>.
#
# Salida, una línea por proceso:
#   PROC:<nombre>\t<pid>\t<release>\t<script>\t<arranque>[\t<ruta>...]
#       release: la carpeta bajo releases/ de su directorio de trabajo; script: la de su
#       script. En los dos, '-' si no está corriendo, '?' si no se pudo leer y '!<ruta>' si
#       está fuera de releases/.
#       arranque: '-' si nada impide verificarlo, '?' si no se pudo leer, o la opción con que
#       el código no sale de un archivo (--eval, '--import data:', '- (stdin)').
#       ruta: cada argumento que resuelve bajo releases/ fuera del release de su directorio,
#       desde releases/ (v1.0.2/dist/server.js).
#   PM:unavailable                    no se encontró pm2 ni systemctl
#   PM:unreadable                     pm2 no devolvió una lista que se pueda leer
#   PROBE:end                         la última línea, solo si el sondeo terminó con 0
# Sin PROBE:end, o con un código distinto de 0, la salida no está completa: PowerShell no la
# interpreta, la verificación falla (ConvertTo-NodeProcessCheck).
#
# Variables reemplazadas por PowerShell:
#   __APP_DIR__         : carpeta de la app (ej: /opt/app/<name>)
#   __NAME__            : nombre de la app (la unidad de systemd)
#   __PROCESS_MANAGER__ : systemd | pm2

# Igual que Manage-NodeProcess.sh: pm2 y node pueden venir de nvm.
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh" 2>/dev/null || true

# La marca de fin la escribe solo esta shell, al salir con 0 (los subshells no heredan el trap).
trap 'rc=$?; [ "$rc" -eq 0 ] && echo "PROBE:end"; exit "$rc"' EXIT

APP_DIR="__APP_DIR__"
NAME="__NAME__"
PROCESS_MANAGER="__PROCESS_MANAGER__"

REL_ROOT="$(readlink -f "$APP_DIR/releases" 2>/dev/null || echo "$APP_DIR/releases")"
APP_REAL="$(readlink -f "$APP_DIR" 2>/dev/null || echo "$APP_DIR")"

# Opciones de node que llevan su valor en el argumento siguiente (si no se escriben --opción=valor),
# para encontrar el script en la línea de comando de systemd. Con una que no esté aquí, su valor
# se toma por el script; si ese archivo no existe, el script no se pudo leer: el sondeo falla,
# no acierta por error.
NODE_VALUE_OPTS=' -r --require --import --loader --experimental-loader -e --eval -p --print -pe --run'
NODE_VALUE_OPTS+=' -C --conditions --env-file --env-file-if-exists --input-type --title --inspect-port'
NODE_VALUE_OPTS+=' --debug-port --unhandled-rejections --dns-result-order --disable-warning'
NODE_VALUE_OPTS+=' --redirect-warnings --diagnostic-dir --report-dir --report-directory'
NODE_VALUE_OPTS+=' --report-filename --report-signal --heapsnapshot-signal --cpu-prof-dir'
NODE_VALUE_OPTS+=' --cpu-prof-name --heap-prof-dir --heap-prof-name --icu-data-dir --openssl-config'
NODE_VALUE_OPTS+=' --watch-path --localstorage-file --experimental-default-type --stack-trace-limit '

# release_of_path <ruta>: el release bajo releases/ de una ruta ya resuelta; '?' si está vacía,
# '!<ruta>' si está fuera de releases/.
release_of_path() {
    local path="$1" rest
    if [ -z "$path" ]; then echo '?'; return; fi
    case "$path" in
        "$REL_ROOT"/*) rest="${path#"$REL_ROOT"/}"; echo "${rest%%/*}" ;;
        *) echo "!$path" ;;
    esac
}

# begin_proc <pid>: el estado del proceso que se lee. CWD, su directorio resuelto, y CWD_REL, el
# release de ese directorio; START, su arranque, y FOREIGN, las rutas de otros releases.
begin_proc() {
    CWD="$(readlink -f "/proc/$1/cwd" 2>/dev/null)"
    CWD_REL="$(release_of_path "$CWD")"
    START='-'
    FOREIGN=()
}

# note_start <opción>: la primera que impide verificar el arranque.
note_start() { [ "$START" = '-' ] && START="$1"; return 0; }

# add_path <argumento>: el argumento, y su valor si es clave=valor, como ruta (ver arriba).
add_path() {
    local cand p rel seen
    local -a cands=("$1")
    case "$1" in *=*) cands+=("${1#*=}") ;; esac
    for cand in "${cands[@]}"; do
        cand="${cand#file://}"
        [ -n "$cand" ] || continue
        case "$cand" in
            /*) p="$cand" ;;
            *) [ -n "$CWD" ] || continue; p="$CWD/$cand" ;;
        esac
        p="$(readlink -f -- "$p" 2>/dev/null)" || continue
        case "$p" in "$REL_ROOT"/*) ;; *) continue ;; esac
        rel="${p#"$REL_ROOT"/}"
        [ "${rel%%/*}" = "$CWD_REL" ] && continue
        rel="${rel//$'\t'/ }"
        for seen in "${FOREIGN[@]}"; do [ "$seen" = "$rel" ] && continue 2; done
        FOREIGN+=("$rel")
    done
}

# check_module <opción> <valor>: un módulo que es una URL y no un archivo trae su propio código.
check_module() {
    case "$2" in
        file:*|node:*) ;;
        [A-Za-z][A-Za-z0-9+.-]*:*) note_start "$1 ${2%%:*}:" ;;
    esac
}

# scan_options <opciones de node...>: las de la línea de comando o las de NODE_OPTIONS.
scan_options() {
    local tok mod=''
    for tok in "$@"; do
        add_path "$tok"
        if [ -n "$mod" ]; then check_module "$mod" "$tok"; mod=''; continue; fi
        case "$tok" in
            -e|--eval|-p|--print|-pe|--run|-i|--interactive|-e=*|--eval=*|-p=*|--print=*|--run=*)
                note_start "${tok%%=*}" ;;
            -r|--require|--import|--loader|--experimental-loader) mod="$tok" ;;
            -r=*|--require=*|--import=*|--loader=*|--experimental-loader=*)
                check_module "${tok%%=*}" "${tok#*=}" ;;
        esac
    done
}

# scan_node_options <pid>: NODE_OPTIONS del entorno con que arrancó el proceso, partido como lo
# parte node: por espacios; entre comillas dobles, '\' escapa el carácter siguiente.
scan_node_options() {
    local line s='' c tok='' i in_str=0 have=0
    local -a opts=()
    if [ ! -r "/proc/$1/environ" ]; then note_start '?'; return; fi
    while IFS= read -r -d '' line; do
        case "$line" in NODE_OPTIONS=*) s="${line#NODE_OPTIONS=}"; break ;; esac
    done < "/proc/$1/environ"
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        if [ "$c" = '\' ] && [ "$in_str" = 1 ]; then
            i=$((i + 1)); tok+="${s:i:1}"; have=1
        elif [ "$c" = '"' ]; then
            in_str=$((1 - in_str))
        elif [ "$c" = ' ' ] && [ "$in_str" = 0 ]; then
            [ "$have" = 1 ] && opts+=("$tok")
            tok=''; have=0
        else
            tok+="$c"; have=1
        fi
    done
    [ "$have" = 1 ] && opts+=("$tok")
    scan_options "${opts[@]}"
}

# print_proc <nombre> <pid> <ruta del script>: la línea del proceso, con su START y su FOREIGN.
print_proc() {
    local name="$1" pid="$2" script="$3" p
    if [ -z "$pid" ] || [ "$pid" = "0" ]; then
        printf 'PROC:%s\t0\t-\t-\t-\n' "$name"
        return
    fi
    printf 'PROC:%s\t%s\t%s\t%s\t%s' "$name" "$pid" "$CWD_REL" \
        "$(release_of_path "$(readlink -f "$script" 2>/dev/null)")" "${START//$'\t'/ }"
    for p in "${FOREIGN[@]}"; do printf '\t%s' "$p"; done
    printf '\n'
}

# systemd_proc <pid>: el MainPID, leído de su línea de comando (ver arriba).
systemd_proc() {
    local pid="$1" exe tok script='' i=1 n
    local -a argv=() opts=() args=()
    begin_proc "$pid"
    { mapfile -d '' -t argv < "/proc/$pid/cmdline"; } 2>/dev/null
    n=${#argv[@]}
    exe="$(readlink -f "/proc/$pid/exe" 2>/dev/null)"
    if [ "$n" -eq 0 ]; then
        note_start '?'
    elif case "$exe" in "$APP_REAL"/*|"$REL_ROOT"/*) true ;; *) false ;; esac; then
        # Un binario nativo de la app: el binario es el script; lo demás, sus argumentos.
        script="$exe"
        args=("${argv[@]:1}")
    else
        while [ "$i" -lt "$n" ]; do
            tok="${argv[$i]}"
            case "$tok" in
                --) i=$((i + 1)); break ;;
                -) note_start '- (stdin)'; break ;;
                -*) opts+=("$tok")
                    case "$NODE_VALUE_OPTS" in
                        *" $tok "*) i=$((i + 1)); [ "$i" -lt "$n" ] && opts+=("${argv[$i]}") ;;
                    esac ;;
                *) break ;;
            esac
            i=$((i + 1))
        done
        if [ "$i" -lt "$n" ] && [ "${argv[$i]}" != '-' ]; then
            script="${argv[$i]}"
            args=("${argv[@]:$((i + 1))}")
            case "$script" in /*) ;; *) script="/proc/$pid/cwd/$script" ;; esac
            [ -e "$script" ] || script=''
        fi
        scan_options "${opts[@]}"
    fi
    for tok in "${args[@]}"; do add_path "$tok"; done
    scan_node_options "$pid"
    print_proc "$NAME" "$pid" "$script"
}

if [ "$PROCESS_MANAGER" = "systemd" ]; then
    if ! command -v systemctl >/dev/null 2>&1; then echo "PM:unavailable"; exit 0; fi
    pid="$(systemctl show -p MainPID --value "$NAME" 2>/dev/null)"
    pid="${pid:-0}"
    if [ "$pid" = "0" ]; then print_proc "$NAME" 0 ''; else systemd_proc "$pid"; fi
    exit 0
fi

if ! command -v pm2 >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1; then
    echo "PM:unavailable"
    exit 0
fi

# Por cada proceso de la app: P<TAB>nombre<TAB>pid<TAB>pm_exec_path; una línea O por opción del
# intérprete; una A por argumento del script, y por el intérprete (por si es una ruta); y E.
pm2 jlist 2>/dev/null | node -e '
    let raw = ""; process.stdin.on("data", d => raw += d).on("end", () => {
        let apps;
        try { apps = JSON.parse(raw.slice(raw.indexOf("["))); } catch (e) { console.log("PM:unreadable"); return; }
        const roots = process.argv.slice(1).map(r => r.replace(/\/+$/, "") + "/");
        const one = v => String(v).replace(/[\t\r\n]/g, " ");
        const list = v => (Array.isArray(v) ? v : typeof v === "string" ? v.split(/\s+/) : []).map(one).filter(x => x !== "");
        for (const p of apps) {
            const e = p.pm2_env || {};
            const paths = [e.pm_cwd || "", e.pm_exec_path || ""];
            if (!paths.some(x => roots.some(r => x.startsWith(r)))) continue;
            console.log(["P", one(p.name || "?"), p.pid || 0, one(e.pm_exec_path || "")].join("\t"));
            for (const a of list(e.node_args).concat(list(e.interpreter_args))) console.log("O\t" + a);
            for (const a of list(e.args).concat(list(e.exec_interpreter))) console.log("A\t" + a);
            console.log("E");
        }
    });' "$APP_DIR" "$APP_REAL" | {
    n=''; pid=0; script=''; opts=(); args=()
    while IFS=$'\t' read -r kind a b c; do
        case "$kind" in
            PM:*) echo "$kind" ;;
            P) n="$a"; pid="$b"; script="$c"; opts=(); args=() ;;
            O) opts+=("$a") ;;
            A) args+=("$a") ;;
            E)
                if [ -z "$pid" ] || [ "$pid" = "0" ]; then print_proc "$n" 0 ''; continue; fi
                begin_proc "$pid"
                scan_options "${opts[@]}"
                for t in "${args[@]}"; do add_path "$t"; done
                scan_node_options "$pid"
                print_proc "$n" "$pid" "$script" ;;
        esac
    done
}
