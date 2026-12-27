#!/bin/bash
# Release-Lib.sh
# Funciones compartidas por los scripts que leen o mueven el symlink 'current' de una app
# desplegada como <app>/releases/<release> + <app>/current (ADR 0026). PowerShell antepone este
# archivo al script que lo usa: no se ejecuta solo.
#
# Historial: <app>/.macss/history, una línea por cada cambio de 'current', con 5 campos
# separados por tabuladores:
#   <fecha UTC ISO 8601>  <acción>  <desde>  <hacia>  <quién>
# acción: deploy | rollback | revert (la vuelta automática de un rollback que no verificó).
# desde:  el release que servía 'current' antes del cambio, o '-' si no había ninguno.
# quién:  usuario@equipo de quien ejecutó el cmdlet. La cuenta del servidor es siempre la de
#         despliegue, así que no sirve para saber quién hizo el cambio.

# Toma el bloqueo de la app para toda la vida del script: un despliegue y un rollback, o dos
# despliegues, no mueven 'current' a la vez. El segundo falla en el acto, sin esperar.
# Con 'sudo' como segundo argumento (APIs con runtime.useSudo, cuya carpeta no es del usuario
# de despliegue), <app>/.macss se crea con sudo y se le entrega a ese usuario: el bloqueo y el
# historial los escribe él, sin sudo.
macss_lock() {
    local dir="$1/.macss"
    if [ "${2:-}" = "sudo" ] && [ ! -w "$dir" ]; then
        sudo mkdir -p "$dir" && sudo chown "$(id -un):$(id -gn)" "$dir"
    fi
    mkdir -p "$dir"
    if ! command -v flock >/dev/null 2>&1; then
        echo "ERROR: falta 'flock' (paquete util-linux) en el servidor; sin él no se puede evitar que dos operaciones muevan 'current' a la vez." >&2
        exit 1
    fi
    exec 9>"$dir/lock"
    if ! flock -n 9; then
        echo "ERROR: otra operación (despliegue o rollback) está en curso en $1. Espere a que termine y repita." >&2
        exit 75
    fi
}

# El release al que apunta 'current' (solo el nombre), o nada si no es un symlink.
macss_current_release() {
    if [ -L "$1/current" ]; then
        basename "$(readlink "$1/current")"
    fi
}

# Qué es 'current' ahora: el release al que apunta, notlink (existe y no es un symlink), none (no
# existe) o unreadable (no se puede saber: la carpeta de la app no existe o no se puede leer).
# Leer el symlink no necesita el bloqueo.
macss_current_state() {
    if [ -L "$1/current" ]; then
        macss_current_release "$1"
    elif [ -e "$1/current" ]; then
        echo "notlink"
    elif [ -d "$1" ] && [ -x "$1" ]; then
        echo "none"
    else
        echo "unreadable"
    fi
}

# Agrega una línea al historial. Si no se puede escribir, avisa y sigue: el cambio de 'current'
# ya está hecho y deshacerlo por no poder registrarlo sería peor.
macss_history_append() {
    local app="$1" action="$2" from="${3:--}" to="$4" actor="$5"
    [ -n "$from" ] || from='-'
    if ! printf '%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$action" "$from" "$to" "$actor" \
            >> "$app/.macss/history" 2>/dev/null; then
        echo "WARNING: el cambio se hizo pero no se pudo registrar en $app/.macss/history." >&2
    fi
}

# 'previous' es el release del que se salió en el último cambio de 'current'. Solo vale si ese
# último cambio es el que dejó 'current' como está: si alguien lo movió a mano después, no se
# adivina y no se imprime nada. Un redespliegue del mismo release (X -> X) no es un cambio: se
# salta y cuenta el anterior.
macss_history_previous() {
    local app="$1" cur
    cur="$(macss_current_release "$app")"
    [ -f "$app/.macss/history" ] || return 0
    awk -F'\t' -v cur="$cur" '
        { to[NR] = $4; from[NR] = $3 }
        END {
            for (i = NR; i >= 1; i--) {
                if (to[i] != cur) exit
                if (from[i] != cur && from[i] != "-") { print from[i]; exit }
            }
        }' "$app/.macss/history"
}
