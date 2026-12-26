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
#            si no, el primer argumento del proceso: la unidad que escribe
#            Manage-NodeProcess.sh en cada reinicio es ExecStart=<node> <entrypoint>
# Una ruta que pasa por 'current' se resuelve al sondear, no al arrancar: lo que la ata al
# arranque es el directorio, que ya se comprueba.
#
# Procesos de la app: en pm2, los que tienen su cwd o su script bajo la carpeta de la app; en
# systemd, el MainPID de la unidad <name>.
#
# Salida, una línea por proceso:
#   PROC:<nombre>\t<pid>\t<release>\t<script>
#       release: la carpeta bajo releases/ de su directorio de trabajo; script: la de su
#       script. En los dos, '-' si no está corriendo, '?' si no se pudo leer y '!<ruta>' si
#       está fuera de releases/
#   PM:unavailable                    no se encontró pm2 ni systemctl
#   PM:unreadable                     pm2 no devolvió una lista que se pueda leer
#
# Variables reemplazadas por PowerShell:
#   __APP_DIR__         : carpeta de la app (ej: /opt/app/<name>)
#   __NAME__            : nombre de la app (la unidad de systemd)
#   __PROCESS_MANAGER__ : systemd | pm2

# Igual que Manage-NodeProcess.sh: pm2 y node pueden venir de nvm.
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh" 2>/dev/null || true

APP_DIR="__APP_DIR__"
NAME="__NAME__"
PROCESS_MANAGER="__PROCESS_MANAGER__"

REL_ROOT="$(readlink -f "$APP_DIR/releases" 2>/dev/null || echo "$APP_DIR/releases")"
APP_REAL="$(readlink -f "$APP_DIR" 2>/dev/null || echo "$APP_DIR")"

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

# script_of_systemd <pid>: la ruta resuelta de lo que ejecuta el MainPID (ver arriba).
script_of_systemd() {
    local pid="$1" exe arg
    exe="$(readlink -f "/proc/$pid/exe" 2>/dev/null)"
    case "$exe" in "$APP_REAL"/*|"$REL_ROOT"/*) echo "$exe"; return ;; esac
    arg="$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | sed -n 2p)"
    [ -n "$arg" ] || return 0
    case "$arg" in /*) ;; *) arg="/proc/$pid/cwd/$arg" ;; esac
    readlink -f "$arg" 2>/dev/null
}

# print_proc <nombre> <pid> <ruta absoluta del script>
print_proc() {
    local name="$1" pid="$2" script="$3"
    if [ -z "$pid" ] || [ "$pid" = "0" ]; then
        printf 'PROC:%s\t0\t-\t-\n' "$name"
        return
    fi
    printf 'PROC:%s\t%s\t%s\t%s\n' "$name" "$pid" \
        "$(release_of_path "$(readlink -f "/proc/$pid/cwd" 2>/dev/null)")" \
        "$(release_of_path "$(readlink -f "$script" 2>/dev/null)")"
}

if [ "$PROCESS_MANAGER" = "systemd" ]; then
    if ! command -v systemctl >/dev/null 2>&1; then echo "PM:unavailable"; exit 0; fi
    pid="$(systemctl show -p MainPID --value "$NAME" 2>/dev/null)"
    pid="${pid:-0}"
    script=""
    [ "$pid" = "0" ] || script="$(script_of_systemd "$pid")"
    print_proc "$NAME" "$pid" "$script"
    exit 0
fi

if ! command -v pm2 >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1; then
    echo "PM:unavailable"
    exit 0
fi

pm2 jlist 2>/dev/null | node -e '
    let raw = ""; process.stdin.on("data", d => raw += d).on("end", () => {
        let apps;
        try { apps = JSON.parse(raw.slice(raw.indexOf("["))); } catch (e) { console.log("PM:unreadable"); return; }
        const roots = process.argv.slice(1).map(r => r.replace(/\/+$/, "") + "/");
        for (const p of apps) {
            const e = p.pm2_env || {};
            const paths = [e.pm_cwd || "", e.pm_exec_path || ""];
            if (paths.some(x => roots.some(r => x.startsWith(r)))) console.log((p.name || "?") + "\t" + (p.pid || 0) + "\t" + (e.pm_exec_path || ""));
        }
    });' "$APP_DIR" "$APP_REAL" | while IFS=$'\t' read -r n pid script; do
    case "$n" in
        PM:*) echo "$n" ;;
        *) print_proc "$n" "$pid" "$script" ;;
    esac
done
