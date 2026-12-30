#!/bin/bash
# ReleaseCheck-NodeApi.sh
# Qué hace completo un release de Publish-NodeApi y qué compara su plan de rollback (ADR 0026,
# ADR 0027). PowerShell lo antepone, después de Release-Lib.sh, a List-Releases.sh y
# Switch-Release.sh: no se ejecuta solo.
#
# Completo = el archivo RELEASE que escribe Install-NodeApi.sh declara ese release, y está el
# entrypoint de publish.yaml. En el cambio de un rollback, además, su .env declara el PORT con
# el que el plan va a verificarlo: el servidor no mueve 'current' a un release que el plan no
# vio así (ADR 0027 §4).
#
# Variables reemplazadas por PowerShell:
#   __ENTRYPOINT__    : runtime.entrypoint de publish.yaml (ej: dist/main.js), relativo al release
#   __EXPECTED_PORT__ : (solo en el cambio de un rollback) el PORT del destino que vio el plan;
#                       sin reemplazar, no se exige
#   __ECOSYSTEM_CWD__ : (solo en el cambio de un rollback) 1 = el ecosystem del destino tiene que
#                       pasar macss_ecosystem_cwd (#148): cada app con cwd en 'current'. La vuelta
#                       automática no lo pide: el release de origen ya corría así
#   __ECOSYSTEM_ROLLBACK_TO__ : (solo en el listado de un rollback con pm2) el destino, o previous: el
#                          plan recibe el veredicto de su ecosystem (macss_release_details: ecocwd
#                          y ecocwdwhy). El de los demás releases no se evalúa: sería correr código
#                          que pm2 no va a cargar. Sin reemplazar, no se evalúa ninguno

MACSS_ENTRYPOINT="__ENTRYPOINT__"
MACSS_EXPECTED_PORT="__EXPECTED_PORT__"
case "$MACSS_EXPECTED_PORT" in __*__) MACSS_EXPECTED_PORT="";; esac
MACSS_ECOSYSTEM_CWD="__ECOSYSTEM_CWD__"
case "$MACSS_ECOSYSTEM_CWD" in __*__) MACSS_ECOSYSTEM_CWD="";; esac
MACSS_ECOSYSTEM_ROLLBACK_TO="__ECOSYSTEM_ROLLBACK_TO__"
case "$MACSS_ECOSYSTEM_ROLLBACK_TO" in __*__) MACSS_ECOSYSTEM_ROLLBACK_TO="";; esac

# >>> macss_ecosystem_cwd (#148). El mismo bloque está en Install-NodeApi.sh,
# Manage-NodeProcess.sh y ReleaseCheck-NodeApi.sh; Pm2EcosystemCwd.Tests.ps1 comprueba que las
# tres copias son idénticas.
#
# Cada app del ecosystem de pm2 tiene que declarar un cwd absoluto que sea 'current' o una carpeta
# dentro, y su script (resuelto contra ese cwd, como pm2) no puede caer en <app>/releases/. Si no,
# pm2 registra el release físico, y un 'pm2 restart', un 'pm2 resurrect' o un rollback siguen
# corriendo ese release sin ninguna señal (#110).
#
# El archivo se evalúa como pm2 lo evalúa un momento después, así que no agrega ejecución de
# código: un .json como expresión JavaScript con vm (sin el BOM, timeout de 1 s), un .cjs/.js con
# require, desde la carpeta del release (pm2 corre desde 'current', que resuelve a la misma carpeta
# física; un .json sin require ni module, que no son globales donde pm2 lo evalúa). Las líneas del
# programa empiezan con MACSS_ECO: para ignorar lo que imprima el propio
# ecosystem. 'timeout 30' acota la evaluación: el instalador la hace con el bloqueo de la app.

# macss_ecosystem_eval <dir> <current>: deja en MACSS_ECO_FILE el ecosystem que usa pm2 en <dir>
# (.json, luego .cjs, luego .js; vacío si no hay), en MACSS_ECO_RC 0 (pasa o no hay), 7 (una app
# no cumple) u 8 (no se pudo evaluar), y en MACSS_ECO_OUT las apps que no cumplen, una por línea
# ('  - <app>: <problema>'), o por qué no se pudo evaluar.
macss_ecosystem_eval() {
    local dir="$1" current="${2%/}" f out="" rc=0 to=""
    MACSS_ECO_FILE=""
    MACSS_ECO_RC=0
    MACSS_ECO_OUT=""
    for f in ecosystem.config.json ecosystem.config.cjs ecosystem.config.js; do
        if [ -f "$dir/$f" ]; then MACSS_ECO_FILE="$f"; break; fi
    done
    [ -n "$MACSS_ECO_FILE" ] || return 0
    if ! command -v node >/dev/null 2>&1; then
        MACSS_ECO_RC=8
        MACSS_ECO_OUT="node no está en el PATH"
        return 0
    fi
    if command -v timeout >/dev/null 2>&1; then to="timeout 30"; fi
    out="$(cd "$dir" && $to node -e '
        const path = require("path"), fs = require("fs"), vm = require("vm");
        const [file, cur0] = process.argv.slice(1);
        const say = s => fs.writeSync(1, "MACSS_ECO:" + String(s).replace(/[\r\n]+/g, " ") + "\n");
        const cannot = e => { say((e && e.message) || e); process.exit(2); };
        process.on("uncaughtException", cannot);
        const norm = p => path.posix.normalize(p).replace(/\/+$/, "") || "/";
        const inside = (p, d) => p === d || p.startsWith(d + "/");
        const current = norm(cur0);
        const full = path.resolve(file);
        let cfg;
        try {
            if (file.endsWith(".json")) {
                const src = fs.readFileSync(full, "utf8").replace(/^\uFEFF/, "");
                // pm2 lo evalúa desde su módulo: require, module y exports no son globales allí.
                ["require", "module", "exports", "__filename", "__dirname"].forEach(k => { delete globalThis[k]; });
                cfg = vm.runInThisContext("(" + src + ")", { filename: full, displayErrors: false, timeout: 1000 });
            } else {
                cfg = require(full);
            }
        } catch (e) { cannot(e); }
        if (cfg === null || typeof cfg !== "object") cannot(file + " no define un objeto con apps, y pm2 no podría cargarlo");
        const list = cfg.apps || cfg.pm2 || cfg;
        const apps = Array.isArray(list) ? list : [list];
        const releases = [norm(path.posix.dirname(current) + "/releases")];
        try { releases.push(fs.realpathSync(releases[0])); } catch (e) {}
        let bad = 0;
        apps.forEach((a, i) => {
            const s = a && (a.script || a.cmd || a.command);
            const name = (a && a.name) || (s ? path.posix.basename(String(s), path.posix.extname(String(s))) : "") || "#" + (i + 1);
            if (!s) {
                const esm = cfg.default !== undefined ? ": parece un módulo ESM (export default), y pm2 lo carga con require; use ecosystem.config.cjs con module.exports" : "";
                cannot("la app " + name + " no declara script, y pm2 no podría arrancarla" + esm);
            }
            const c = a.cwd;
            const n = typeof c === "string" && c.startsWith("/") ? norm(c) : "";
            let why = "";
            if (n === "" || !inside(n, current)) {
                why = c === undefined ? "sin cwd" : "cwd " + JSON.stringify(c);
            } else if (String(s).indexOf(" ") < 0) {
                const exec = norm(path.posix.resolve(n, String(s)));
                if (releases.some(r => inside(exec, r))) why = "script " + JSON.stringify(s) + " dentro de releases/";
            }
            if (why) { bad++; say("  - " + name + ": " + why); }
        });
        process.exit(bad ? 1 : 0);
    ' "$MACSS_ECO_FILE" "$current" 2>&1)" || rc=$?
    MACSS_ECO_OUT="$(printf '%s\n' "$out" | sed -n 's/^MACSS_ECO://p')"
    case "$rc" in
        0) ;;
        1) MACSS_ECO_RC=7 ;;
        124)
            MACSS_ECO_RC=8
            MACSS_ECO_OUT="su evaluación no terminó en 30 s"
            ;;
        *)
            MACSS_ECO_RC=8
            [ -n "$MACSS_ECO_OUT" ] || MACSS_ECO_OUT="node terminó con código $rc"
            ;;
    esac
    return 0
}

# macss_ecosystem_cwd <dir> <current> [enforce|warn]: 0 si el ecosystem de <dir> pasa (o no hay);
# si no, el mensaje en stderr y 7 u 8 (ver macss_ecosystem_eval). Con warn solo avisa y devuelve
# 0: es la vuelta automática a un release que ya corría así, y no se puede dejar sin arrancar.
macss_ecosystem_cwd() {
    local dir="$1" current="${2%/}" mode="${3:-enforce}" level="ERROR"
    macss_ecosystem_eval "$dir" "$current"
    [ "$MACSS_ECO_RC" = 0 ] && return 0
    [ "$mode" = "warn" ] && level="AVISO"
    if [ "$MACSS_ECO_RC" = 7 ]; then
        echo "$level: $MACSS_ECO_FILE no declara un cwd dentro de $current, o tiene el script en releases/, en estas apps de pm2:" >&2
        printf '%s\n' "$MACSS_ECO_OUT" >&2
        echo "  Así pm2 registra el directorio físico del release, y un 'pm2 restart', un 'pm2 resurrect'" >&2
        echo "  o un rollback seguirían corriendo ese release (#110). Corríjalo de una de estas formas:" >&2
        echo "    - declare cwd: '$current' (o una carpeta dentro de current) en cada app de $MACSS_ECO_FILE," >&2
        echo "      con su script dentro de current o relativo a él;" >&2
        echo "    - o declare runtime.processes en publish.yaml: el ecosystem.config.json que genera el módulo" >&2
        echo "      ya lo declara (y tiene prioridad sobre $MACSS_ECO_FILE, que puede quitar del repositorio)." >&2
    else
        echo "$level: no se pudo evaluar $MACSS_ECO_FILE para revisar el cwd de sus apps: $MACSS_ECO_OUT" >&2
        echo "  Se evalúa como lo hace pm2 (un .json como expresión JavaScript, un .cjs/.js con require):" >&2
        echo "  pm2 tampoco podría cargarlo así." >&2
    fi
    if [ "$mode" = "warn" ]; then
        echo "  Se arranca igual: es la vuelta a un release que ya corría así." >&2
        return 0
    fi
    return "$MACSS_ECO_RC"
}
# <<< macss_ecosystem_cwd

# macss_release_port <dir>: el valor de PORT en el .env del release (se sigue el enlace, si lo
# es); vacío si no lo declara o no se puede leer.
macss_release_port() {
    [ -r "$1/.env" ] || return 0
    tr -d '\r' < "$1/.env" | sed -nE "s/^[[:space:]]*(export[[:space:]]+)?PORT[[:space:]]*=[[:space:]]*[\"']?([0-9]+)[\"']?[[:space:]]*\$/\2/p" | tail -n 1
}

# macss_release_check <dir> <release>: RC_PROBLEM (vacío si está completo), RC_VERSION y
# RC_DEPLOYED_AT (los dos del archivo RELEASE).
macss_release_check() {
    local d="$1" r="$2" port
    RC_PROBLEM=""
    RC_VERSION=""
    RC_DEPLOYED_AT=""
    if [ -f "$d/RELEASE" ]; then
        RC_VERSION="$(sed -n 's/^version=//p' "$d/RELEASE" | head -n 1)"
        RC_DEPLOYED_AT="$(sed -n 's/^deployed_at=//p' "$d/RELEASE" | head -n 1)"
        if ! grep -qxF "release=$r" "$d/RELEASE"; then
            RC_PROBLEM="RELEASE no declara $r"
        fi
    else
        RC_PROBLEM="falta RELEASE"
    fi
    if [ ! -f "$d/$MACSS_ENTRYPOINT" ]; then
        RC_PROBLEM="${RC_PROBLEM:+$RC_PROBLEM, }falta $MACSS_ENTRYPOINT"
    fi
    if [ -n "$MACSS_EXPECTED_PORT" ]; then
        port="$(macss_release_port "$d")"
        if [ -z "$port" ]; then
            RC_PROBLEM="${RC_PROBLEM:+$RC_PROBLEM, }su .env no declara PORT"
        elif [ "$port" != "$MACSS_EXPECTED_PORT" ]; then
            RC_PROBLEM="${RC_PROBLEM:+$RC_PROBLEM, }su PORT es $port y el plan vio $MACSS_EXPECTED_PORT"
        fi
    fi
    if [ "$MACSS_ECOSYSTEM_CWD" = "1" ]; then
        macss_ecosystem_eval "$d" "${d%/releases/*}/current"
        if [ "$MACSS_ECO_RC" = 7 ]; then
            RC_PROBLEM="${RC_PROBLEM:+$RC_PROBLEM, }su $MACSS_ECO_FILE no declara un cwd dentro de current en: $(macss_ecosystem_oneline)"
        elif [ "$MACSS_ECO_RC" != 0 ]; then
            RC_PROBLEM="${RC_PROBLEM:+$RC_PROBLEM, }no se pudo evaluar su $MACSS_ECO_FILE: $(macss_ecosystem_oneline)"
        fi
    fi
    return 0
}

# macss_release_env_source <dir>: de dónde sale el .env del release, en RC_ENV_SOURCE:
#   file      un archivo, o un enlace a un archivo del propio release
#   shared    un enlace que resuelve dentro de shared/ de la app
#   external  un enlace a otro sitio; RC_ENV_LINK es la ruta a la que resuelve
#   none      no hay .env
macss_release_env_source() {
    local d="$1" env="$1/.env" rd sd
    RC_ENV_SOURCE=none
    RC_ENV_LINK=""
    if [ ! -L "$env" ]; then
        if [ -f "$env" ]; then RC_ENV_SOURCE=file; fi
        return 0
    fi
    # La carpeta de la app es la que contiene releases/.
    rd="$(readlink -f "$d")"
    sd="$(readlink -f "${d%/releases/*}/shared")"
    RC_ENV_LINK="$(readlink -f "$env" 2>/dev/null || readlink "$env")"
    case "$RC_ENV_LINK" in
        "$sd"/*) RC_ENV_SOURCE=shared ;;
        "$rd"/*) RC_ENV_SOURCE=file ;;
        *) RC_ENV_SOURCE=external ;;
    esac
    return 0
}

# macss_ecosystem_oneline: MACSS_ECO_OUT en una línea ('<app>: <problema>; ...').
macss_ecosystem_oneline() {
    printf '%s\n' "$MACSS_ECO_OUT" | sed -e 's/^  - //' -e '/^$/d' | paste -sd ';' - | sed 's/;/; /g'
}

# macss_release_details <dir> <release>: lo que el plan del rollback compara entre el release
# activo y el destino.
#   env        file | shared | external | none: ver macss_release_env_source
#   envlink    (solo external) la ruta a la que resuelve el enlace
#   envkeys    los NOMBRES de las claves del .env, separados por comas. Nunca los valores: el
#              sed los corta aquí, en el servidor, como el sondeo del contrato (issue #79)
#   port       el valor de PORT, la única excepción declarada: el healthcheck lo necesita y
#              no es un secreto
#   ecosystem  el ecosystem de pm2 que trae el release (el generado o uno escrito a mano)
#   ecocwd     (solo el destino de __ECOSYSTEM_ROLLBACK_TO__, si no es 'current' y no pasa) 7 u 8: el
#              veredicto de macss_ecosystem_cwd
#   ecocwdwhy  (junto con ecocwd) las apps que no cumplen, o por qué no se pudo evaluar
macss_release_details() {
    local d="$1" r="$2" env="$1/.env" keys f
    macss_release_env_source "$d"
    printf 'DETAIL:%s\tenv\t%s\n' "$r" "$RC_ENV_SOURCE"
    if [ "$RC_ENV_SOURCE" = "external" ]; then
        printf 'DETAIL:%s\tenvlink\t%s\n' "$r" "$RC_ENV_LINK"
    fi
    if [ -r "$env" ]; then
        keys="$(tr -d '\r' < "$env" | sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=.*/\2/p' | sort -u | tr '\n' ',')"
        printf 'DETAIL:%s\tenvkeys\t%s\n' "$r" "${keys%,}"
        printf 'DETAIL:%s\tport\t%s\n' "$r" "$(macss_release_port "$d")"
    fi
    # El mismo orden en que lo busca Manage-NodeProcess.sh: el primero que exista es el que usa pm2.
    for f in ecosystem.config.json ecosystem.config.cjs ecosystem.config.js; do
        if [ -f "$d/$f" ]; then
            printf 'DETAIL:%s\tecosystem\t%s\n' "$r" "$f"
            break
        fi
    done
    # El rollback a un release cuyo ecosystem lo ancla no se puede hacer (#148): el plan lo bloquea.
    # Solo el destino, y 'current' no es destino de un rollback.
    local app="${d%/releases/*}" dest="$MACSS_ECOSYSTEM_ROLLBACK_TO"
    if [ "$dest" = "previous" ]; then dest="$(macss_history_previous "$app")"; fi
    if [ -n "$dest" ] && [ "$r" = "$dest" ] && [ "$(macss_current_release "$app")" != "$r" ]; then
        macss_ecosystem_eval "$d" "$app/current"
        if [ "$MACSS_ECO_RC" != 0 ]; then
            printf 'DETAIL:%s\tecocwd\t%s\n' "$r" "$MACSS_ECO_RC"
            printf 'DETAIL:%s\tecocwdwhy\t%s\n' "$r" "$(macss_ecosystem_oneline)"
        fi
    fi
    return 0
}
