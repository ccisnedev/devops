#!/bin/bash
# Prune-Releases.sh
# Borra releases viejos de una app desplegada como <app>/releases/<release> + <app>/current: la
# retención de releases.keep (ADR 0033). Va precedido de Release-Lib.sh. No sube, mueve 'current'
# ni reinicia nada.
#
# Qué borrar lo decide PowerShell (Select-ReleasesToPrune), con el mismo cálculo en -Plan y en
# -Apply. Este script no elige: borra solo los releases que recibe, y antes vuelve a comprobar
# todo bajo el bloqueo de la app, porque entre el sondeo y este momento pudo pasar algo:
#   - 'current' sigue siendo el que vio el sondeo (si no, otra operación cambió la app: no borra
#     nada);
#   - cada release: un nombre que escribe el módulo, una carpeta real (no un symlink) que resuelve
#     a <app>/releases/<release>, y que no es current, ni previous según el historial, ni uno de
#     los protegidos que recibe (el recién desplegado), ni está en uso (macss_releases_in_use:
#     procesos, pm2, systemd). Si no se puede saber qué está en uso, no borra nada.
#
# Cada release se borra en dos pasos: primero se renombra a releases/.prune-<release>-<pid> (un
# solo rename(2): ningún listado ni rollback lo ve a medias, porque los nombres que empiezan con
# '.' no se listan) y después se borra esa carpeta con rm -rf --one-file-system. Si el rm falla,
# la carpeta oculta queda y la salida la nombra. Cada borrado agrega una línea prune al historial.
#
# Salida, una línea por release:
#   PRUNED:<release>\t<KB>     borrado (y registrado)
#   KEPT:<release>\t<motivo>   no se borró: al volver a comprobar, estaba protegido
#   GONE:<release>             ya no existía
#   FAILED:<release>\t<motivo> no se pudo borrar
#
# Códigos de salida:
#   0  se borró todo lo que se podía borrar (los KEPT y GONE no son un error)
#   1  la app no tiene un 'current' que sea symlink, o falta flock
#   3  'current' ya no es el que vio el sondeo: no se borró nada
#   5  al menos un FAILED
#   6  no se pudo saber qué releases están en uso: no se borró nada
#   75 otra operación está en curso (bloqueo)
#
# Variables reemplazadas por PowerShell:
#   __APP_DIR__          : carpeta de la app (ej: /var/www/<name> o /opt/app/<name>)
#   __RELEASES__         : los releases a borrar, separados por espacios
#   __EXPECTED_CURRENT__ : el release que el sondeo vio en 'current'
#   __PROTECT__          : (opcional) releases que no se borran aunque estén en la lista (el
#                          recién desplegado), separados por espacios
#   __UNIT__             : (opcional) la unidad de systemd de la app, para el sondeo de uso
#   __ACTOR__            : usuario@equipo de quien ejecuta el cmdlet (queda en el historial)
#   __USE_SUDO__         : (opcional) "1" si la carpeta de la app no es del usuario de despliegue
#                          (runtime.useSudo de las APIs); sin reemplazar, "0"

set -u

APP_DIR="__APP_DIR__"
RELEASES="__RELEASES__"
EXPECTED_CURRENT="__EXPECTED_CURRENT__"
PROTECT="__PROTECT__"
case "$PROTECT" in __*__) PROTECT="";; esac
UNIT="__UNIT__"
case "$UNIT" in __*__) UNIT="";; esac
ACTOR="__ACTOR__"
case "$ACTOR" in __*__) ACTOR="desconocido";; esac
USE_SUDO="__USE_SUDO__"
case "$USE_SUDO" in __*__) USE_SUDO="0";; esac
if [ "$USE_SUDO" = "1" ]; then SUDO="sudo"; LOCK_MODE="sudo"; else SUDO=""; LOCK_MODE=""; fi

macss_lock "$APP_DIR" $LOCK_MODE

if [ ! -L "$APP_DIR/current" ]; then
    echo "ERROR: $APP_DIR/current no es un symlink; sin saber qué release está activo no se borra nada." >&2
    exit 1
fi
CUR="$(macss_current_release "$APP_DIR")"
if [ "$CUR" != "$EXPECTED_CURRENT" ]; then
    echo "ERROR: 'current' cambió desde el sondeo: ahora es $CUR (el sondeo vio $EXPECTED_CURRENT). No se borró nada." >&2
    exit 3
fi
PREV="$(macss_history_previous "$APP_DIR")"

ROOT="$(readlink -f "$APP_DIR/releases")"
USAGE="$(macss_releases_in_use "$APP_DIR" "$UNIT")"
if ! printf '%s\n' "$USAGE" | grep -qx 'USAGE:ok'; then
    why="$(printf '%s\n' "$USAGE" | sed -n 's/^USAGE:unknown\t//p' | head -n 1)"
    echo "ERROR: no se pudo saber qué releases están en uso (${why:-el sondeo no terminó}). No se borró nada." >&2
    exit 6
fi

# El motivo por el que un release no se puede borrar ahora, o nada si se puede.
protected_why() {
    local r="$1" p use
    if ! macss_valid_release_name "$r"; then echo "nombre no válido"; return; fi
    if [ "$r" = "$CUR" ]; then echo "es current"; return; fi
    if [ -n "$PREV" ] && [ "$r" = "$PREV" ]; then echo "es previous"; return; fi
    for p in ${KEEP_LIST[@]+"${KEEP_LIST[@]}"}; do
        if [ "$r" = "$p" ]; then echo "recién desplegado"; return; fi
    done
    use="$(printf '%s\n' "$USAGE" | awk -F'\t' -v r="INUSE:$r" '$1 == r { print $2; exit }')"
    if [ -n "$use" ]; then echo "en uso: $use"; return; fi
}

# Las listas se separan con read -a: sin expansión de comodines, un nombre con '*' sigue siendo
# ese nombre (y no pasa macss_valid_release_name).
read -ra TO_PRUNE <<< "$RELEASES"
read -ra KEEP_LIST <<< "$PROTECT"

FAILS=0
for r in ${TO_PRUNE[@]+"${TO_PRUNE[@]}"}; do
    why="$(protected_why "$r")"
    if [ -n "$why" ]; then
        printf 'KEPT:%s\t%s\n' "$r" "$why"
        continue
    fi
    d="$APP_DIR/releases/$r"
    if [ -L "$d" ]; then
        printf 'KEPT:%s\t%s\n' "$r" "es un symlink, no una carpeta del módulo"
        continue
    fi
    if [ ! -e "$d" ]; then
        printf 'GONE:%s\n' "$r"
        continue
    fi
    if [ ! -d "$d" ] || [ "$(readlink -f "$d")" != "$ROOT/$r" ]; then
        printf 'KEPT:%s\t%s\n' "$r" "no resuelve a una carpeta de $APP_DIR/releases"
        continue
    fi

    kb="$(du -sk "$d" 2>/dev/null | cut -f1)"
    trash="$ROOT/.prune-$r-$$"
    if ! err="$($SUDO mv -T -- "$d" "$trash" 2>&1)"; then
        printf 'FAILED:%s\t%s\n' "$r" "no se pudo apartar: ${err//$'\n'/ }"
        FAILS=$((FAILS + 1))
        continue
    fi
    if ! err="$($SUDO rm -rf --one-file-system -- "$trash" 2>&1)" || [ -e "$trash" ]; then
        printf 'FAILED:%s\t%s\n' "$r" "quedó a medio borrar en $trash: ${err//$'\n'/ }"
        FAILS=$((FAILS + 1))
        macss_history_append "$APP_DIR" prune "$r" "-" "$ACTOR"
        continue
    fi
    printf 'PRUNED:%s\t%s\n' "$r" "${kb:-0}"
    macss_history_append "$APP_DIR" prune "$r" "-" "$ACTOR"
done

if [ "$FAILS" -gt 0 ]; then exit 5; fi
exit 0
