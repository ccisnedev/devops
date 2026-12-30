#!/bin/bash
# Prune-Releases.sh
# Borra releases viejos de una app desplegada como <app>/releases/<release> + <app>/current: la
# retención de releases.keep (ADR 0033). Va precedido de Release-Lib.sh. No sube, mueve 'current'
# ni reinicia nada.
#
# Qué borrar lo decide PowerShell (Select-ReleasesToPrune), con el mismo cálculo en -Plan y en
# -Apply. Este script no elige: borra solo los releases que recibe, y antes vuelve a comprobar
# todo bajo el bloqueo de la app, porque entre el sondeo y este momento pudo pasar algo:
#   - 'current' apunta exactamente a releases/<release> (no a una cadena de symlinks ni a una
#     subcarpeta) y sigue siendo el que vio el sondeo (si no, no borra nada);
#   - cada release: un nombre que escribe el módulo, una carpeta real (no un symlink) que resuelve
#     a <app>/releases/<release>, y que no es current, ni previous según el historial, ni uno de
#     los protegidos que recibe (el recién desplegado), ni está en uso (macss_releases_in_use:
#     procesos, pm2, systemd). Si no se puede saber qué está en uso, no borra nada.
#
# El borrado va en dos fases, para que el bloqueo dure lo que dura un rename y no lo que dura
# borrar gigas (un -RollbackTo previous puede hacer falta justo entonces):
#   1. bajo el bloqueo: cada release se renombra a releases/.prune-<release>-<pid>-<arranque>
#      (un solo rename(2), el punto sin vuelta atrás: ningún listado ni rollback lo ve después,
#      porque los nombres que empiezan con '.' no se listan) y queda en .macss/prune.log, con el
#      nombre de la carpeta apartada. <pid>-<arranque> identifica a este proceso (un pid se
#      reutiliza; el par no). También se adoptan las carpetas que dejó un borrado anterior que ya no
#      corre: solo las que tienen esa forma, con un nombre de release del módulo, y que figuran en
#      prune.log (una .prune-* hecha a mano no se toca). Se renombran a
#      .prune-<release>-s<pid viejo>-<pid>-<arranque>, que no choca con un release del mismo nombre
#      que se borra ahora. Las de un borrado que sigue vivo no se tocan.
#   2. sin el bloqueo: rm -rf --one-file-system de cada carpeta apartada. Si falla, la carpeta
#      queda, la salida la nombra, y el siguiente borrado la vuelve a intentar.
#
# Salida, una línea por release o carpeta:
#   PRUNED:<release>           borrado (y registrado)
#   SWEPT:<carpeta>            una .prune-* que dejó un borrado anterior, borrada
#   KEPT:<release>\t<motivo>   no se borró: al volver a comprobar, estaba protegido
#   GONE:<release>             ya no existía
#   FAILED:<release o carpeta>\t<motivo> no se pudo borrar
# El tamaño de lo borrado lo sabe el sondeo: aquí no se mide otra vez.
#
# Códigos de salida:
#   0  se borró todo lo que se podía borrar (los KEPT y GONE no son un error)
#   1  la app no tiene un 'current' que sea symlink, o falta flock
#   3  'current' ya no es el que vio el sondeo: no se borró nada
#   4  'current' no apunta exactamente a un release de releases/: no se borró nada
#   5  al menos un FAILED
#   6  no se pudo saber qué releases están en uso: no se borró nada
#   75 otra operación está en curso (bloqueo)
#
# Variables reemplazadas por PowerShell:
#   __APP_DIR__          : carpeta de la app (ej: /var/www/<name> o /opt/app/<name>)
#   __RELEASES__         : los releases a borrar, separados por espacios (puede ser vacío: solo
#                          se barren las .prune-* que quedaron)
#   __EXPECTED_CURRENT__ : el release que el sondeo vio en 'current'
#   __PROTECT__          : (opcional) releases que no se borran aunque estén en la lista (el
#                          recién desplegado), separados por espacios
#   __UNIT__             : (opcional) la unidad de systemd de la app, para el sondeo de uso
#   __ACTOR__            : usuario@equipo de quien ejecuta el cmdlet (queda en prune.log)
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
ME_START="$(macss_proc_ticks $$)" || ME_START=0

if [ ! -L "$APP_DIR/current" ]; then
    echo "ERROR: $APP_DIR/current no es un symlink; sin saber qué release está activo no se borra nada." >&2
    exit 1
fi
ROOT="$(readlink -f "$APP_DIR/releases")"
CUR="$(macss_current_release "$APP_DIR")"
if ! macss_current_exact "$APP_DIR"; then
    echo "ERROR: 'current' no apunta a un release de releases/ ($APP_DIR/current llega a $(readlink -f "$APP_DIR/current" 2>/dev/null || echo '?')). No se borró nada." >&2
    exit 4
fi
if [ "$CUR" != "$EXPECTED_CURRENT" ]; then
    echo "ERROR: 'current' cambió desde el sondeo: ahora es $CUR (el sondeo vio $EXPECTED_CURRENT). No se borró nada." >&2
    exit 3
fi
PREV="$(macss_history_previous "$APP_DIR")"

USAGE="$(macss_releases_in_use "$APP_DIR" "$UNIT")"
if ! printf '%s\n' "$USAGE" | grep -qx 'USAGE:ok'; then
    why="$(printf '%s\n' "$USAGE" | sed -n 's/^USAGE:unknown\t//p' | head -n 1)"
    echo "ERROR: no se pudo saber qué releases están en uso (${why:-el sondeo no terminó}). No se borró nada." >&2
    exit 6
fi

# El motivo por el que un release no se puede borrar ahora, o nada si se puede.
protected_why() {
    local r="$1" p use
    if ! macss_valid_release_name "$r"; then echo "no es un nombre de release del módulo"; return; fi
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
TRASH=()   # carpetas apartadas, para la fase 2
LABEL=()   # lo que se informa de cada una: PRUNED:<release> o SWEPT:<carpeta>

# ── Fase 1, bajo el bloqueo ─────────────────────────────────────────────────────────────────
# Las carpetas de un borrado anterior que ya no corre: se adoptan con el pid de este. Las de un
# borrado que sigue (fase 2 de otra corrida) no se tocan.
for t in "$ROOT"/.prune-*; do
    [ -d "$t" ] && [ ! -L "$t" ] || continue
    name="${t##*/}"
    macss_trash_parse "$name" && macss_trash_recorded "$APP_DIR" "$name" || continue
    ! macss_trash_alive "$MACSS_T_PID" "$MACSS_T_START" || continue
    base="$MACSS_T_MID"
    if [[ "$base" =~ ^(.+)-s[0-9]+$ ]]; then base="${BASH_REMATCH[1]}"; fi
    adopted="$ROOT/.prune-$base-s$MACSS_T_PID-$$-$ME_START"
    err=''
    if [ -e "$adopted" ] || ! err="$($SUDO mv -T -- "$t" "$adopted" 2>&1)"; then
        err="${err:-ya existe $adopted}"
        printf 'FAILED:%s\t%s\n' "$name" "no se pudo apartar para barrerla: ${err//$'\n'/ }"
        FAILS=$((FAILS + 1))
        continue
    fi
    macss_prune_log_append "$APP_DIR" sweep "$name" "${adopted##*/}" "$ACTOR"
    TRASH+=("$adopted"); LABEL+=("SWEPT:$name")
done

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
    trash="$ROOT/.prune-$r-$$-$ME_START"
    err=''
    if [ -e "$trash" ] || ! err="$($SUDO mv -T -- "$d" "$trash" 2>&1)"; then
        err="${err:-ya existe $trash}"
        printf 'FAILED:%s\t%s\n' "$r" "no se pudo apartar: ${err//$'\n'/ }"
        FAILS=$((FAILS + 1))
        continue
    fi
    macss_prune_log_append "$APP_DIR" prune "$r" "${trash##*/}" "$ACTOR"
    TRASH+=("$trash"); LABEL+=("PRUNED:$r")
done

# ── Fase 2, sin el bloqueo ──────────────────────────────────────────────────────────────────
# Lo apartado ya no es un release: un despliegue o un rollback pueden correr mientras se borra.
flock -u 9
exec 9>&-

i=0
while [ "$i" -lt "${#TRASH[@]}" ]; do
    t="${TRASH[$i]}"
    label="${LABEL[$i]}"
    if ! err="$($SUDO rm -rf --one-file-system -- "$t" 2>&1)" || [ -e "$t" ]; then
        printf 'FAILED:%s\t%s\n' "${label#*:}" "quedó a medio borrar en $t: ${err//$'\n'/ }"
        FAILS=$((FAILS + 1))
    else
        printf '%s\n' "$label"
    fi
    i=$((i + 1))
done

if [ "$FAILS" -gt 0 ]; then exit 5; fi
exit 0
