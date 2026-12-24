#!/bin/bash
# Test-NodeProcessRelease.sh
# Sondeo de solo lectura: desde qué release corren los procesos vivos de una API (ADR 0027).
#
# Un healthcheck en verde no dice qué release responde. pm2 puede seguir corriendo un release
# viejo después de mover 'current' (guarda rutas resueltas, #110), y un proceso que el
# ecosystem nuevo ya no declara no se reinicia nunca. Lo que no engaña es el directorio de
# trabajo del proceso vivo: /proc/<pid>/cwd se resolvió cuando el proceso arrancó.
#
# Procesos de la app: en pm2, los que tienen su cwd o su script bajo la carpeta de la app; en
# systemd, el MainPID de la unidad <name>.
#
# Salida, una línea por proceso:
#   PROC:<nombre>\t<pid>\t<release>   release: la carpeta bajo releases/ desde la que corre;
#                                     '-' si no está corriendo, '?' si no se pudo leer su
#                                     directorio, '!<ruta>' si corre fuera de releases/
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

release_of() {
    local pid="$1" cwd rest
    if [ -z "$pid" ] || [ "$pid" = "0" ]; then echo '-'; return; fi
    cwd="$(readlink -f "/proc/$pid/cwd" 2>/dev/null)"
    if [ -z "$cwd" ]; then echo '?'; return; fi
    case "$cwd" in
        "$REL_ROOT"/*) rest="${cwd#"$REL_ROOT"/}"; echo "${rest%%/*}" ;;
        *) echo "!$cwd" ;;
    esac
}

if [ "$PROCESS_MANAGER" = "systemd" ]; then
    if ! command -v systemctl >/dev/null 2>&1; then echo "PM:unavailable"; exit 0; fi
    pid="$(systemctl show -p MainPID --value "$NAME" 2>/dev/null)"
    printf 'PROC:%s\t%s\t%s\n' "$NAME" "${pid:-0}" "$(release_of "${pid:-0}")"
    exit 0
fi

if ! command -v pm2 >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1; then
    echo "PM:unavailable"
    exit 0
fi

APP_REAL="$(readlink -f "$APP_DIR" 2>/dev/null || echo "$APP_DIR")"
pm2 jlist 2>/dev/null | node -e '
    let raw = ""; process.stdin.on("data", d => raw += d).on("end", () => {
        let apps;
        try { apps = JSON.parse(raw.slice(raw.indexOf("["))); } catch (e) { console.log("PM:unreadable"); return; }
        const roots = process.argv.slice(1).map(r => r.replace(/\/+$/, "") + "/");
        for (const p of apps) {
            const e = p.pm2_env || {};
            const paths = [e.pm_cwd || "", e.pm_exec_path || ""];
            if (paths.some(x => roots.some(r => x.startsWith(r)))) console.log((p.name || "?") + "\t" + (p.pid || 0));
        }
    });' "$APP_DIR" "$APP_REAL" | while IFS=$'\t' read -r n pid; do
    case "$n" in
        PM:*) echo "$n" ;;
        *) printf 'PROC:%s\t%s\t%s\n' "$n" "$pid" "$(release_of "$pid")" ;;
    esac
done
