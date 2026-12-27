#!/bin/bash
# Test-NodeProcessRelease.sh
# Sondeo de solo lectura, después de reiniciar una API: las fallas operativas comunes (ADR 0027 §6).
#
# No prueba qué código responde: eso lo prueba health.releaseField, en el healthcheck. Aquí se
# busca lo que suele salir mal al reiniciar, y la configuración de arranque del operador
# (opciones de node, módulos que se precargan, el entorno) se toma como confiable:
#   - un proceso de la app que no se reinició o corre desde otro release. pm2 puede seguir
#     corriendo un release viejo después de mover 'current' (guarda rutas resueltas, #110), y un
#     proceso que el ecosystem nuevo ya no declara no se reinicia nunca. Se lee el directorio de
#     trabajo del proceso vivo (/proc/<pid>/cwd, resuelto cuando arrancó) y el script que ejecuta:
#       pm2      pm_exec_path, la ruta absoluta del script que pm2 arrancó
#       systemd  /proc/<pid>/exe si es un binario nativo de la app (como el de Publish-DartApi);
#                si no, el primer argumento de la línea de comando que no es una opción de node
#                (la unidad que escribe Manage-NodeProcess.sh es ExecStart=<node> <entrypoint>).
#                Si ese archivo no existe, el script no se pudo leer.
#   - un arranque cuyo código no sale de un archivo: --eval, -e, --print, -p, -pe, --run,
#     -i/--interactive o el script '-' (la entrada). Los nombres de opción se comparan como los
#     lee node, con '_' igual a '-'. Las opciones del intérprete salen de node_args e
#     interpreter_args de pm2 (en modo cluster pm2 reescribe la línea de comando) o de la línea
#     de comando del MainPID.
#
# Procesos de la app:
#   pm2      los que tienen su directorio (el que registró pm2 o el del proceso vivo) o su script,
#            resueltos, bajo la carpeta de la app: un alias como /srv/x -> releases/<id> cuenta.
#            También los que llevan un nombre que declara el ecosystem de current (el .cjs o .js
#            se carga como lo carga pm2 al arrancar), o <name> sin ecosystem: corran desde donde
#            corran. Un nombre declarado que no corre se informa.
#   systemd  el MainPID de la unidad <name>.
#
# Salida:
#   PROC:<nombre>\t<pid>\t<release>\t<script>\t<arranque>
#       release: la carpeta bajo releases/ de su directorio de trabajo; script: la de su
#       script. En los dos, '-' si no está corriendo, '?' si no se pudo leer y '!<ruta>' si
#       está fuera de releases/.
#       arranque: '-' si su código sale de un archivo, '?' si no se pudo leer, o la opción con
#       que no (--eval, '- (stdin)').
#   PM:unavailable                    no se encontró pm2 ni systemctl
#   PM:unreadable                     pm2 no devolvió una lista que se pueda leer
#   PM:ecosystem                      el ecosystem de current no se pudo leer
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
NODE_VALUE_OPTS=' -r --require --import --loader --experimental-loader'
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
        *) echo "!${path//$'\t'/ }" ;;
    esac
}

# eval_option <opción>: la opción, si con ella el código no sale de un archivo.
eval_option() {
    local n="${1%%=*}"
    n="${n//_/-}"
    case "$n" in
        -e|--eval|-p|--print|-pe|--run|-i|--interactive) echo "$n" ;;
    esac
}

# print_proc <nombre> <pid> <ruta del script> <arranque>: la línea del proceso.
print_proc() {
    local name="$1" pid="$2" script="$3" start="$4"
    if [ -z "$pid" ] || [ "$pid" = "0" ]; then
        printf 'PROC:%s\t0\t-\t-\t-\n' "$name"
        return
    fi
    printf 'PROC:%s\t%s\t%s\t%s\t%s\n' "$name" "$pid" \
        "$(release_of_path "$(readlink -f "/proc/$pid/cwd" 2>/dev/null)")" \
        "$(release_of_path "$(readlink -f "$script" 2>/dev/null)")" "${start//$'\t'/ }"
}

# systemd_proc <pid>: el MainPID, leído de su línea de comando (ver arriba).
systemd_proc() {
    local pid="$1" exe tok n script='' start='-' i=1 count
    local -a argv=()
    { mapfile -d '' -t argv < "/proc/$pid/cmdline"; } 2>/dev/null
    count=${#argv[@]}
    exe="$(readlink -f "/proc/$pid/exe" 2>/dev/null)"
    if [ "$count" -eq 0 ]; then
        start='?'
    elif case "$exe" in "$APP_REAL"/*|"$REL_ROOT"/*) true ;; *) false ;; esac; then
        script="$exe"   # un binario nativo de la app: el binario es el script
    else
        while [ "$i" -lt "$count" ]; do
            tok="${argv[$i]}"
            case "$tok" in
                --) i=$((i + 1)); break ;;
                -) start='- (stdin)'; break ;;
                -*) n="$(eval_option "$tok")"
                    if [ -n "$n" ]; then start="$n"; break; fi
                    case "$tok" in
                        *=*) ;;
                        *) case "$NODE_VALUE_OPTS" in *" ${tok//_/-} "*) i=$((i + 1)) ;; esac ;;
                    esac ;;
                *) break ;;
            esac
            i=$((i + 1))
        done
        if [ "$start" = '-' ] && [ "$i" -lt "$count" ]; then
            script="${argv[$i]}"
            case "$script" in /*) ;; *) script="/proc/$pid/cwd/$script" ;; esac
            [ -e "$script" ] || script=''
        fi
    fi
    print_proc "$NAME" "$pid" "$script" "$start"
}

if [ "$PROCESS_MANAGER" = "systemd" ]; then
    if ! command -v systemctl >/dev/null 2>&1; then echo "PM:unavailable"; exit 0; fi
    pid="$(systemctl show -p MainPID --value "$NAME" 2>/dev/null)"
    pid="${pid:-0}"
    if [ "$pid" = "0" ]; then print_proc "$NAME" 0 '' '-'; else systemd_proc "$pid"; fi
    exit 0
fi

if ! command -v pm2 >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1; then
    echo "PM:unavailable"
    exit 0
fi

# Por cada proceso de la app: P<TAB>nombre<TAB>pid<TAB>pm_exec_path (al final: puede
# estar vacío), una línea O por opción del intérprete, y E. Un nombre declarado que no corre: P
# con pid 0.
pm2_out="$(pm2 jlist 2>/dev/null | node -e '
    const fs = require("fs"), path = require("path");
    let raw = ""; process.stdin.on("data", d => raw += d).on("end", () => {
        let apps;
        try { apps = JSON.parse(raw.slice(raw.indexOf("["))); } catch (e) { console.log("PM:unreadable"); return; }
        const [appDir, name] = process.argv.slice(1);
        const real = p => { try { return p ? fs.realpathSync(p) : ""; } catch (e) { return ""; } };
        const root = (real(appDir) || appDir).replace(/\/+$/, "");
        const under = p => p === root || p.startsWith(root + "/");
        const one = v => String(v).replace(/[\t\r\n]/g, " ");
        const list = v => (Array.isArray(v) ? v : typeof v === "string" ? v.split(/\s+/) : []).map(one).filter(x => x !== "");

        let names = null;
        for (const f of ["ecosystem.config.json", "ecosystem.config.cjs", "ecosystem.config.js"]) {
            const file = path.join(appDir, "current", f);
            if (!fs.existsSync(file)) continue;
            try {
                const cfg = f.endsWith(".json") ? JSON.parse(fs.readFileSync(file, "utf8")) : require(file);
                names = [].concat((cfg && cfg.apps) || cfg || []).map(a => a && (a.name ||
                    (a.script ? path.basename(String(a.script), path.extname(String(a.script))) : ""))).filter(Boolean).map(String);
            } catch (e) { console.log("PM:ecosystem"); return; }
            break;
        }
        if (!names) names = [name];

        const seen = new Set();
        for (const p of apps) {
            const e = p.pm2_env || {};
            const paths = [e.pm_cwd, e.pm_exec_path, p.pid ? "/proc/" + p.pid + "/cwd" : ""].map(real);
            if (!paths.some(x => x && under(x)) && !names.includes(String(p.name))) continue;
            seen.add(String(p.name));
            console.log(["P", one(p.name || "?"), p.pid || 0, one(e.pm_exec_path || "")].join("\t"));
            for (const a of list(e.node_args).concat(list(e.interpreter_args))) console.log("O\t" + a);
            console.log("E");
        }
        for (const n of names) if (!seen.has(n)) { console.log(["P", one(n), 0, ""].join("\t")); console.log("E"); }
    });' "$APP_DIR" "$NAME")"

n=''; pid=0; script=''; start='-'
while IFS=$'\t' read -r kind a b c; do
    case "$kind" in
        PM:*) echo "$kind"; exit 0 ;;
        P) n="$a"; pid="$b"; script="$c"; start='-' ;;
        O) if [ "$start" = '-' ]; then
               if [ "$a" = '-' ]; then start='- (stdin)'; else o="$(eval_option "$a")"; [ -n "$o" ] && start="$o"; fi
           fi ;;
        E) print_proc "$n" "$pid" "$script" "$start" ;;
    esac
done <<< "$pm2_out"
exit 0
