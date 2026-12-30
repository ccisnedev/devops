#!/bin/bash
# Release-Lib.sh
# Funciones compartidas por los scripts que leen o mueven el symlink 'current' de una app
# desplegada como <app>/releases/<release> + <app>/current (ADR 0026). PowerShell antepone este
# archivo al script que lo usa: no se ejecuta solo.
#
# Historial: <app>/.macss/history, una línea por cada cambio de 'current', con 5 campos
# separados por tabuladores (y un sexto opcional):
#   <fecha UTC ISO 8601>  <acción>  <desde>  <hacia>  <quién>  [<boot_id>:<ticks>]
# acción: deploy | rollback | revert (la vuelta automática de un rollback que no verificó).
# desde:  el release que servía 'current' antes del cambio, o '-' si no había ninguno.
# quién:  usuario@equipo de quien ejecutó el cmdlet. La cuenta del servidor es siempre la de
#         despliegue, así que no sirve para saber quién hizo el cambio.
# boot_id:ticks: en qué arranque del sistema y en qué momento de ese arranque se hizo el cambio,
#         en el mismo reloj que la fecha de arranque de un proceso (/proc/<pid>/stat), que no
#         salta cuando se corrige la hora. Lo usa la retención (ADR 0033); los lectores anteriores
#         solo leen los campos 1 a 4.
# Los borrados de la retención no mueven 'current' y no van aquí: van a <app>/.macss/prune.log
# (ADR 0033, más abajo).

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
    local app="$1" action="$2" from="${3:--}" to="$4" actor="$5" mark
    [ -n "$from" ] || from='-'
    mark="$(macss_clock_mark)"
    if ! printf '%s\t%s\t%s\t%s\t%s%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$action" "$from" "$to" "$actor" \
            "${mark:+$'\t'$mark}" >> "$app/.macss/history" 2>/dev/null; then
        echo "WARNING: el cambio se hizo pero no se pudo registrar en $app/.macss/history." >&2
    fi
}

# <boot_id>:<ticks> de este momento: el arranque del sistema y el campo 22 de /proc/<pid>/stat de
# un proceso que arranca ahora (cat), el mismo reloj en que el kernel dice cuándo arrancó cada
# proceso. Nada si no se puede leer.
macss_clock_mark() {
    local boot stat rest
    local -a f
    { read -r boot < /proc/sys/kernel/random/boot_id; } 2>/dev/null || return 0
    stat="$(cat /proc/self/stat 2>/dev/null)" || return 0
    rest="${stat##*) }"
    read -ra f <<< "$rest"
    if [[ "$boot" =~ ^[0-9a-f-]{8,64}$ ]] && [[ "${f[19]:-}" =~ ^[0-9]+$ ]]; then
        printf '%s:%s' "$boot" "${f[19]}"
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

# ─── Retención de releases (releases.keep, ADR 0033) ─────────────────────────────────────────
#
# Los borrados no van al historial: el historial sigue siendo una línea por cada cambio de
# 'current' (los módulos anteriores leen previous de su última línea). Van a
# <app>/.macss/prune.log, 5 campos separados por tabuladores:
#   <fecha UTC ISO 8601>  <acción>  <release o carpeta>  <carpeta apartada>  <quién>
# acción: prune (un release borrado por la retención) | sweep (una carpeta .prune-* que dejó un
#         borrado que no terminó, barrida después).
# carpeta apartada: el nombre con que quedó en releases/ hasta borrarse,
#         .prune-<release>-<pid>-<arranque>. Solo se barre una carpeta .prune-* que figura aquí.

# Cuánto se espera a pm2, a node y a systemctl en el sondeo de uso, en segundos (más 5 para un
# proceso que no termina con SIGTERM: timeout -k). Un daemon de pm2 colgado no puede dejar la app
# bloqueada: si no contesta a tiempo, no se sabe qué está en uso y no se borra nada. Son tres
# llamadas como mucho, así que el sondeo tiene el bloqueo, como mucho, 3 * (30 + 5) s más lo que
# tarde en recorrer /proc.
MACSS_PM2_TIMEOUT="${MACSS_PM2_TIMEOUT:-30}"

# El único nombre de release que la retención acepta borrar: la forma que escribe el módulo
# (v1.2.3+abc1234, v1.2.3-rc.1+abc1234-dirty, v1.2.3 sin git). Una carpeta que alguien dejó en
# releases/ con otro nombre (backup_2024, old) no se toca nunca. LC_ALL=C: los rangos son ASCII.
macss_valid_release_name() {
    local LC_ALL=C
    [ "${#1}" -le 200 ] && [[ "$1" =~ ^v[0-9][A-Za-z0-9.+-]*$ ]]
}

# macss_release_of <ruta> <raíz de releases>: el release que contiene la ruta, o nada.
macss_release_of() {
    local rest
    case "$1" in
        "$2"/*) rest="${1#"$2"/}"; printf '%s\n' "${rest%%/*}" ;;
    esac
}

# Si 'current' apunta exactamente a una carpeta <app>/releases/<release>, ya resuelta. Con una
# cadena de symlinks (current -> live -> releases/X) o una subcarpeta (current -> releases/X/dist),
# el nombre que lee macss_current_release no es el de un release: la retención no borra nada.
macss_current_exact() {
    local app="$1" cur root real
    cur="$(macss_current_release "$app")"
    root="$(readlink -f "$app/releases" 2>/dev/null)"
    real="$(readlink -f "$app/current" 2>/dev/null)"
    [ -n "$cur" ] && [ -n "$root" ] && [ "$real" = "$root/$cur" ] && [ -d "$real" ]
}

# Agrega una línea a prune.log. Si no se puede escribir, avisa y sigue: el borrado ya se hizo.
macss_prune_log_append() {
    local app="$1" action="$2" what="$3" trash="$4" actor="$5"
    if ! printf '%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$action" "$what" "$trash" "$actor" \
            >> "$app/.macss/prune.log" 2>/dev/null; then
        echo "WARNING: se borró $what pero no se pudo registrar en $app/.macss/prune.log." >&2
    fi
}

# El campo 22 de /proc/<pid>/stat: cuándo arrancó el proceso, en ticks (CLK_TCK) desde el
# arranque del sistema. El nombre del proceso va entre paréntesis y puede tener espacios: los
# campos se cuentan desde el último ')'.
macss_proc_ticks() {
    local stat='' rest
    local -a f
    { read -r stat < "/proc/$1/stat"; } 2>/dev/null || return 1
    rest="${stat##*) }"
    read -ra f <<< "$rest"
    [[ "${f[19]:-}" =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "${f[19]}"
}

# Una carpeta que apartó la retención: .prune-<release>-<pid>-<arranque> (el pid del borrado y
# cuándo arrancó, en ticks: un pid se reutiliza, el par no). Deja el release, el pid y el
# arranque en MACSS_T_MID, MACSS_T_PID y MACSS_T_START; falla si el nombre no tiene esa forma o
# el release no es un nombre del módulo.
macss_trash_parse() {
    local n="${1##*/}" LC_ALL=C
    [[ "$n" =~ ^\.prune-(.+)-([0-9]+)-([0-9]+)$ ]] || return 1
    MACSS_T_MID="${BASH_REMATCH[1]}"; MACSS_T_PID="${BASH_REMATCH[2]}"; MACSS_T_START="${BASH_REMATCH[3]}"
    macss_valid_release_name "$MACSS_T_MID"
}

# Si el borrado que apartó la carpeta sigue corriendo: el mismo pid, arrancado en el mismo tick.
macss_trash_alive() {
    [ "$(macss_proc_ticks "$1" 2>/dev/null)" = "$2" ]
}

# Si prune.log registra la carpeta (cuarto campo de un prune o un sweep): una carpeta .prune-*
# que alguien hizo a mano no se barre nunca.
macss_trash_recorded() {
    [ -f "$1/.macss/prune.log" ] &&
        awk -F'\t' -v n="$2" '$4 == n && ($2 == "prune" || $2 == "sweep") { f = 1 } END { exit !f }' "$1/.macss/prune.log"
}

# Las carpetas .prune-* de releases/ que dejó la retención (un borrado apartado que todavía no
# terminó, o que terminó mal): STALE:<carpeta>\t<KB>\t<alive|dead>. alive: el proceso que la
# borra sigue vivo. Las que no tienen la forma del módulo o no figuran en prune.log no se listan:
# no son de la retención.
macss_stale_prunes() {
    local app="$1" t kb state
    for t in "$app"/releases/.prune-*; do
        [ -d "$t" ] && [ ! -L "$t" ] || continue
        macss_trash_parse "$t" && macss_trash_recorded "$app" "${t##*/}" || continue
        if macss_trash_alive "$MACSS_T_PID" "$MACSS_T_START"; then state=alive; else state=dead; fi
        kb="$(du -sk "$t" 2>/dev/null | cut -f1)"
        printf 'STALE:%s\t%s\t%s\n' "${t##*/}" "${kb:-0}" "$state"
    done
}

# Una línea INUSE: por proceso. Solo el pid y su nombre (comm): nunca la línea de comando ni el
# entorno, que pueden llevar secretos.
macss_inuse_line() {
    local comm=''
    [ -n "$2" ] || return 0
    { read -r comm < "/proc/$1/comm"; } 2>/dev/null
    printf 'INUSE:%s\tpid %s (%s): %s\n' "$2" "$1" "${comm//$'\t'/ }" "$3"
}

# Una fecha del historial (2026-12-01T10:00:00Z) en segundos epoch, en REPLY, sin un 'date' por
# línea. Falla si no tiene esa forma.
macss_iso_epoch() {
    local LC_ALL=C y m d era yoe mp doe
    [[ "$1" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$ ]] || return 1
    y=$((10#${BASH_REMATCH[1]})); m=$((10#${BASH_REMATCH[2]})); d=$((10#${BASH_REMATCH[3]}))
    # Días desde 1970-01-01 del calendario gregoriano (el algoritmo days_from_civil).
    if [ "$m" -le 2 ]; then y=$((y - 1)); fi
    era=$((y / 400)); yoe=$((y - era * 400)); mp=$(((m + 9) % 12))
    doe=$((yoe * 365 + yoe / 4 - yoe / 100 + (153 * mp + 2) / 5 + d - 1))
    REPLY=$(( (era * 146097 + doe - 719468) * 86400 + 10#${BASH_REMATCH[4]} * 3600 + 10#${BASH_REMATCH[5]} * 60 + 10#${BASH_REMATCH[6]} ))
}

# Lee el historial una vez por sondeo, para saber a qué release llevaba 'current' cuando arrancó
# un proceso (macss_release_at). Deja, por cada cambio de 'current' en el orden del archivo (el
# orden real, aunque la hora haya saltado): MACSS_H_TO, MACSS_H_FROM, MACSS_H_E (la fecha en
# epoch), MACSS_H_TK (los ticks del cambio, si fue en este arranque del sistema) y MACSS_H_OB (1
# si fue en otro arranque: antes que cualquier proceso vivo). Y:
#   MACSS_WALL_OK  0 si la hora del servidor saltó desde algún cambio (la fecha de un cambio de
#                  este arranque no coincide con btime + sus ticks: un salto hacia adelante, como
#                  el de una VM que vuelve de un estado guardado) o va hacia atrás en el archivo.
#                  Entonces las fechas no sirven para comparar con el arranque de un proceso.
#   MACSS_TICKED   cuántos cambios son de este arranque y tienen ticks
#   MACSS_LASTOB   el índice del último cambio de otro arranque (-1 si no hay): los cambios
#                  anteriores a él en el archivo también son de antes de este arranque
#   MACSS_HAND     1 si 'current' cambió después del último cambio del historial (apunta a otro
#                  release, o el symlink es más nuevo): alguien lo movió a mano
#   MACSS_SW_M     la fecha del symlink 'current'
macss_history_load() {
    local app="$1" ts act from to who mark me e tk ob prev='' dd n cur
    MACSS_H_TO=(); MACSS_H_FROM=(); MACSS_H_E=(); MACSS_H_TK=(); MACSS_H_OB=()
    MACSS_WALL_OK=1; MACSS_TICKED=0; MACSS_HAND=0; MACSS_SW_M=''; MACSS_LASTOB=-1
    MACSS_TCK="$(getconf CLK_TCK 2>/dev/null)"
    [[ "$MACSS_TCK" =~ ^[0-9]+$ ]] && [ "$MACSS_TCK" -gt 0 ] || MACSS_TCK=100
    MACSS_BTIME="$(awk '$1 == "btime" { print $2 }' /proc/stat 2>/dev/null)"
    [[ "$MACSS_BTIME" =~ ^[0-9]+$ ]] || MACSS_BTIME=''
    me=''
    { read -r me < /proc/sys/kernel/random/boot_id; } 2>/dev/null
    [ -f "$app/.macss/history" ] || return 0
    while IFS=$'\t' read -r ts act from to who mark; do
        case "$act" in deploy|rollback|revert) ;; *) continue ;; esac
        e=''
        if macss_iso_epoch "$ts"; then e="$REPLY"; fi
        tk=''; ob=0
        if [ -n "$me" ] && [[ "$mark" =~ ^([0-9a-f-]{8,64}):([0-9]+)$ ]]; then
            if [ "${BASH_REMATCH[1]}" = "$me" ]; then
                tk="${BASH_REMATCH[2]}"; MACSS_TICKED=$((MACSS_TICKED + 1))
            else
                ob=1
            fi
        fi
        if [ -n "$e" ]; then
            if [ -n "$prev" ] && [ "$e" -lt $((prev - 2)) ]; then MACSS_WALL_OK=0; fi
            prev="$e"
            if [ -n "$tk" ]; then
                if [ -z "$MACSS_BTIME" ]; then
                    MACSS_WALL_OK=0
                else
                    dd=$((e - MACSS_BTIME - tk / MACSS_TCK))
                    if [ "$dd" -gt 3 ] || [ "$dd" -lt -3 ]; then MACSS_WALL_OK=0; fi
                fi
            fi
        fi
        if [ "$ob" = 1 ]; then MACSS_LASTOB=${#MACSS_H_TO[@]}; fi
        MACSS_H_TO+=("$to"); MACSS_H_FROM+=("$from"); MACSS_H_E+=("$e"); MACSS_H_TK+=("$tk"); MACSS_H_OB+=("$ob")
    done < "$app/.macss/history"
    n=${#MACSS_H_TO[@]}
    [ "$n" -gt 0 ] || return 0
    cur="$(macss_current_release "$app")"
    [ "$cur" = "${MACSS_H_TO[n - 1]}" ] || MACSS_HAND=1
    MACSS_SW_M="$(stat -c %Y "$app/current" 2>/dev/null)"
    if [[ "$MACSS_SW_M" =~ ^[0-9]+$ ]] && [ -n "${MACSS_H_E[n - 1]}" ] && [ "$MACSS_SW_M" -gt $((MACSS_H_E[n - 1] + 2)) ]; then
        MACSS_HAND=1
    fi
}

# macss_release_at <ticks> <current>: los releases a los que pudo llevar <app>/current a un
# proceso que arrancó en <ticks> (de este arranque del sistema), uno por línea; nada si no se
# puede saber. Necesita macss_history_load.
#   - Cada cambio del historial quedó antes, después o cerca (2 s) del arranque del proceso: por
#     los ticks si el cambio es de este arranque, y siempre antes si es de otro arranque o está
#     antes, en el archivo, de un cambio de otro arranque. Un cambio sin ticks (de un módulo
#     anterior) no se ubica por su fecha: un salto de hora hacia adelante después de escribirlo
#     (una VM que vuelve de un estado guardado) mueve btime y no la fecha, y no hay cómo notarlo;
#     tampoco sirve comparar su fecha con btime, por el mismo salto. Queda sin ubicar.
#   - El proceso arrancó después del último cambio que quedó antes y antes del primero que quedó
#     después: el release es el 'hacia' de aquel, y si hay cambios que no se pudieron ubicar entre
#     los dos (o cerca del arranque), también los de esos cambios. Si el orden no cierra, o no hay
#     ningún cambio antes del arranque, no se sabe.
#   - Si arrancó después del último cambio del historial y 'current' se movió a mano después, solo
#     se sabe si arrancó después de la fecha del symlink, y solo si la hora es confiable (hay
#     cambios de este arranque con ticks y ninguno dice que la hora saltó).
#   La fecha del symlink no decide sola: una copia con cp -a, rsync -a o tar, un touch -h o un
#   salto de hora la dejan más vieja que el cambio real.
macss_release_at() {
    local T="$1" cur="$2" n i s tk W='' mg lb=-1 fa=-1 r
    local -a st=() out=()
    n=${#MACSS_H_TO[@]}
    [ "$n" -gt 0 ] || return 0
    mg=$((2 * MACSS_TCK))
    if [ -n "$MACSS_BTIME" ]; then W=$((MACSS_BTIME + T / MACSS_TCK)); fi
    for ((i = 0; i < n; i++)); do
        tk="${MACSS_H_TK[i]}"
        if [ "${MACSS_H_OB[i]}" = 1 ] || [ "$i" -lt "$MACSS_LASTOB" ]; then
            s=b
        elif [ -n "$tk" ]; then
            if [ $((tk + mg)) -lt "$T" ]; then s=b; elif [ "$tk" -gt $((T + mg)) ]; then s=a; else s=n; fi
        else
            s=u
        fi
        st[i]="$s"
        if [ "$s" = b ]; then lb=$i; fi
        if [ "$s" = a ] && [ "$fa" -lt 0 ]; then fa=$i; fi
    done
    [ "$fa" -ge 0 ] || fa=$n
    [ "$lb" -lt "$fa" ] || return 0
    if [ "$lb" -lt 0 ]; then
        [ "$fa" -gt 0 ] || return 0
        for ((i = 0; i < fa; i++)); do [ "${st[i]}" = n ] || return 0; done
    fi
    if [ "$fa" -eq "$n" ] && [ "$MACSS_HAND" = 1 ]; then
        if [ "$lb" -eq $((n - 1)) ] && [ "$MACSS_WALL_OK" = 1 ] && [ "$MACSS_TICKED" -gt 0 ] && [ -n "$W" ] &&
                [[ "$MACSS_SW_M" =~ ^[0-9]+$ ]] && [ -n "${MACSS_H_E[n - 1]}" ] &&
                [ "$MACSS_SW_M" -gt $((MACSS_H_E[n - 1] + 2)) ] && [ "$W" -gt $((MACSS_SW_M + 2)) ]; then
            printf '%s\n' "$cur"
        fi
        return 0
    fi
    if [ "$lb" -ge 0 ]; then out+=("${MACSS_H_TO[lb]}"); fi
    for ((i = lb + 1; i < fa; i++)); do out+=("${MACSS_H_FROM[i]}" "${MACSS_H_TO[i]}"); done
    if [ "$fa" -lt "$n" ]; then out+=("${MACSS_H_FROM[fa]}"); fi
    for r in ${out[@]+"${out[@]}"}; do
        if [ "$r" != "-" ] && [ -n "$r" ]; then printf '%s\n' "$r"; fi
    done | sort -u
}

# Los procesos que este usuario puede ver en /proc. El kernel da cwd, exe, los archivos abiertos
# (un log, una base SQLite) y los mapeados (un módulo nativo .node, una biblioteca) con la ruta ya
# resuelta, así que se comparan con la raíz resuelta de releases/. En la línea de comando se
# miran las rutas absolutas, escritas bajo releases/ (resuelta o tal cual) o bajo <app>/current:
# 'current' se resolvió cuando el proceso arrancó, y si después se movió, el proceso sigue
# leyendo del release de entonces (macss_release_at). Si no se puede saber cuál era, una línea
# UNKNOWN: con el pid.
macss_inuse_procs() {
    local root="$1" lit="$2" app="$3" pat path target pid what rest line f arg appreal cur start comm r
    local -a argv rels
    local -A via=()
    appreal="$(readlink -f "$app" 2>/dev/null)"
    pat="$(printf '%s' "$root" | sed 's/[][*?\\]/\\&/g')/*"
    while IFS=$'\t' read -r path target; do
        pid="${path#/proc/}"; pid="${pid%%/*}"
        case "${path#/proc/"$pid"/}" in
            cwd) what='directorio de trabajo' ;;
            exe) what='ejecutable' ;;
            *)   what='archivo abierto' ;;
        esac
        # El kernel marca con ' (deleted)' una carpeta que ya no existe.
        macss_inuse_line "$pid" "$(macss_release_of "${target% (deleted)}" "$root")" "$what"
    done < <(find /proc/[0-9]*/cwd /proc/[0-9]*/exe /proc/[0-9]*/fd -maxdepth 1 -lname "$pat" -printf '%p\t%l\n' 2>/dev/null)
    while IFS= read -r line; do
        pid="${line#/proc/}"; pid="${pid%%/*}"
        rest="${line#*"$root"/}"
        macss_inuse_line "$pid" "${rest%%/*}" 'archivo mapeado'
    done < <(grep -F -- "$root/" /proc/[0-9]*/maps 2>/dev/null)
    for f in /proc/[0-9]*/cmdline; do
        argv=()
        { mapfile -d '' -t argv < "$f"; } 2>/dev/null || continue
        pid="${f#/proc/}"; pid="${pid%%/*}"
        for arg in ${argv[@]+"${argv[@]}"}; do
            case "$arg" in
                "$root"/*) rest="${arg#"$root"/}" ;;
                "$lit"/*)  rest="${arg#"$lit"/}" ;;
                "$app/current"|"$app/current/"*) via[$pid]=1; continue ;;
                "$appreal/current"|"$appreal/current/"*) [ -n "$appreal" ] && via[$pid]=1; continue ;;
                *) continue ;;
            esac
            macss_inuse_line "$pid" "${rest%%/*}" 'línea de comando'
        done
    done
    [ "${#via[@]}" -gt 0 ] || return 0
    cur="$(macss_current_release "$app")"
    macss_history_load "$app"
    for pid in "${!via[@]}"; do
        start="$(macss_proc_ticks "$pid")" || continue
        mapfile -t rels < <(macss_release_at "$start" "$cur")
        if [ "${#rels[@]}" -eq 0 ]; then
            comm=''
            { read -r comm < "/proc/$pid/comm"; } 2>/dev/null
            echo "UNKNOWN:pid $pid (${comm//$'\t'/ }) arrancó por $app/current y no se puede saber qué release era (el historial no lo dice, 'current' se movió a mano o la hora del servidor saltó); reinícielo o espere a que termine"
            continue
        fi
        for r in "${rels[@]}"; do
            macss_inuse_line "$pid" "$r" "línea de comando por 'current' (el release de 'current' cuando arrancó)"
        done
    done
}

# pm2: los procesos registrados, corran o no (un 'pm2 restart' o 'pm2 resurrect' los vuelve a
# arrancar desde ahí, #110): pm_cwd y pm_exec_path del daemon (pm2 jlist) y del dump que usa
# 'pm2 resurrect'. Solo se le pregunta al daemon si ya corre: pm2.pid tiene que ser un proceso vivo
# que se llame PM2 (un pid viejo puede ser ahora otro proceso, y 'pm2 jlist' sin daemon arranca
# uno). pm2 y node tienen MACSS_PM2_TIMEOUT segundos, y no heredan el descriptor del bloqueo (9).
# La lista de pm2 trae el entorno de cada proceso; node la lee y solo saca esas dos rutas. Si hay
# algo que leer y no se puede, la última línea es UNKNOWN:<por qué> y el código es 1.
macss_inuse_pm2() {
    local root="$1" lit="$2" home="${PM2_HOME:-$HOME/.pm2}" alive=0 dump='' pid=''
    [ -d "$home" ] || return 0
    # pm2.pid no termina en salto de línea: con read se perdería; $(...) lo lee entero.
    pid="$(cat "$home/pm2.pid" 2>/dev/null)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null &&
            tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q 'PM2'; then
        alive=1
    fi
    [ -s "$home/dump.pm2" ] && dump="$home/dump.pm2"
    [ "$alive" = 1 ] || [ -n "$dump" ] || return 0
    (
        export NVM_DIR="$HOME/.nvm"
        [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh" >/dev/null 2>&1
        if ! command -v node >/dev/null 2>&1; then
            echo "UNKNOWN:pm2 tiene procesos en $home y no hay node para leer su lista"; exit 1
        fi
        tmo=()
        if command -v timeout >/dev/null 2>&1; then tmo=(timeout -k 5 "$MACSS_PM2_TIMEOUT"); fi
        list='[]'
        if [ "$alive" = 1 ]; then
            if ! command -v pm2 >/dev/null 2>&1; then
                echo "UNKNOWN:el daemon de pm2 corre y no se encontró el comando pm2"; exit 1
            fi
            list="$(${tmo[@]+"${tmo[@]}"} pm2 jlist 2>/dev/null 9>&-)"
            rc=$?
            if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then echo "UNKNOWN:pm2 jlist no respondió en $MACSS_PM2_TIMEOUT s (¿daemon de pm2 colgado?)"; exit 1; fi
            if [ "$rc" -ne 0 ]; then echo "UNKNOWN:pm2 jlist falló (código $rc)"; exit 1; fi
        fi
        printf '%s' "$list" | ${tmo[@]+"${tmo[@]}"} node -e '
            const fs = require("fs");
            const [root, lit, dump] = process.argv.slice(1);
            const one = v => String(v).replace(/[\t\r\n]/g, " ");
            const real = p => { try { return fs.realpathSync(p); } catch (e) { return ""; } };
            const rel = p => {
                if (!p) return "";
                for (const c of [real(String(p)), String(p)]) {
                    for (const base of [root, lit]) {
                        if (c.startsWith(base + "/")) return c.slice(base.length + 1).split("/")[0];
                    }
                }
                return "";
            };
            let raw = "";
            process.stdin.on("data", d => raw += d).on("end", () => {
                let live, saved = [];
                try { live = JSON.parse(raw.slice(raw.indexOf("["))); } catch (e) { process.exit(2); }
                if (dump) { try { saved = JSON.parse(fs.readFileSync(dump, "utf8")); } catch (e) { process.exit(3); } }
                const show = (list, where) => {
                    for (const p of [].concat(list || [])) {
                        const e = (p && p.pm2_env) || p || {};
                        const name = one((p && p.name) || e.name || "?");
                        for (const k of ["pm_cwd", "pm_exec_path"]) {
                            const r = rel(e[k]);
                            if (r) console.log("INUSE:" + one(r) + "\tpm2 " + name + ": " + k + where);
                        }
                    }
                };
                show(live, "");
                show(saved, " (dump de pm2 resurrect)");
            });' "$root" "$lit" "$dump" 9>&- || { echo "UNKNOWN:no se pudo leer la lista de pm2 ($home)"; exit 1; }
    )
}
# systemd: WorkingDirectory y las rutas de ExecStart de la unidad de la app, si existe. Una sola
# llamada, con MACSS_PM2_TIMEOUT: si systemctl no contesta, UNKNOWN:<por qué>.
macss_inuse_systemd() {
    local root="$1" lit="$2" unit="$3" out line v tok r rc tmo=()
    local -a toks
    [ -n "$unit" ] && command -v systemctl >/dev/null 2>&1 || return 0
    if command -v timeout >/dev/null 2>&1; then tmo=(timeout -k 5 "$MACSS_PM2_TIMEOUT"); fi
    out="$(${tmo[@]+"${tmo[@]}"} systemctl show -p WorkingDirectory -p ExecStart -- "$unit" 2>/dev/null 9>&-)"
    rc=$?
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
        echo "UNKNOWN:systemctl show $unit no respondió en $MACSS_PM2_TIMEOUT s"; return 0
    fi
    while IFS= read -r line; do
        v="${line%%=*}"
        case "$v" in WorkingDirectory|ExecStart) ;; *) continue ;; esac
        read -ra toks <<< "${line#*=}"
        for tok in ${toks[@]+"${toks[@]}"}; do
            tok="${tok#*=}"
            case "$tok" in /*) ;; *) continue ;; esac
            r="$(macss_release_of "$(readlink -f "$tok" 2>/dev/null)" "$root")"
            [ -n "$r" ] || r="$(macss_release_of "$tok" "$lit")"
            if [ -n "$r" ]; then printf 'INUSE:%s\tsystemd %s: %s\n' "$r" "$unit" "$v"; fi
        done
    done <<< "$out"
}

# Qué releases usa algo que corre o que puede volver a arrancar: una línea
# INUSE:<release>\t<qué> por uso (procesos, pm2, systemd, y el release que contiene lo que sirve
# 'current' si 'current' no apunta exactamente a un release) y, al final, USAGE:ok si se pudo
# mirar todo o USAGE:unknown\t<por qué> si no. Sin USAGE:ok la retención no borra nada.
# Límite: los procesos de otros usuarios no se ven en /proc (salvo lo que declaran pm2 y systemd),
# ni lo que todavía no corre (una tarea de cron que arranca desde un release).
macss_releases_in_use() {
    local app="$1" unit="${2:-}" root pm2out procout sdout why served
    root="$(readlink -f "$app/releases" 2>/dev/null)"
    if [ -z "$root" ] || [ ! -d "$root" ]; then echo "USAGE:ok"; return 0; fi
    pm2out="$(macss_inuse_pm2 "$root" "$app/releases")"
    procout="$(macss_inuse_procs "$root" "$app/releases" "$app")"
    sdout="$(macss_inuse_systemd "$root" "$app/releases" "$unit")"
    {
        if [ -L "$app/current" ] && ! macss_current_exact "$app"; then
            served="$(macss_release_of "$(readlink -f "$app/current" 2>/dev/null)" "$root")"
            if [ -n "$served" ]; then printf "INUSE:%s\tlo sirve 'current'\n" "$served"; fi
        fi
        printf '%s\n' "$procout" | grep '^INUSE:' || true
        printf '%s\n' "$pm2out" | grep '^INUSE:' || true
        printf '%s\n' "$sdout" | grep '^INUSE:' || true
    } | sort -u
    why="$(printf '%s\n%s\n%s\n' "$pm2out" "$procout" "$sdout" | sed -n 's/^UNKNOWN://p' | head -n 1)"
    if [ -n "$why" ]; then printf 'USAGE:unknown\t%s\n' "$why"; else echo "USAGE:ok"; fi
}
