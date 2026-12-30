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

# ─── Retención de releases (releases.keep, ADR 0033) ─────────────────────────────────────────
#
# Los borrados no van al historial: el historial sigue siendo una línea por cada cambio de
# 'current' (los módulos anteriores leen previous de su última línea). Van a
# <app>/.macss/prune.log, con los mismos 5 campos:
#   <fecha UTC ISO 8601>  <acción>  <release o carpeta>  -  <quién>
# acción: prune (un release borrado por la retención) | sweep (una carpeta .prune-* que dejó un
#         borrado que no terminó, barrida después).

# Cuánto se espera a pm2 y a node en el sondeo de uso, en segundos. Un daemon de pm2 colgado no
# puede dejar la app bloqueada: si no contesta a tiempo, no se sabe qué está en uso y no se borra
# nada.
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
    local app="$1" action="$2" what="$3" actor="$4"
    if ! printf '%s\t%s\t%s\t-\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$action" "$what" "$actor" \
            >> "$app/.macss/prune.log" 2>/dev/null; then
        echo "WARNING: se borró $what pero no se pudo registrar en $app/.macss/prune.log." >&2
    fi
}

# El pid que dejó una carpeta .prune-<release>-<pid>, o nada si el nombre no lo trae.
macss_stale_pid() {
    local n="${1##*/}"
    n="${n##*-}"
    if [[ "$n" =~ ^[0-9]+$ ]]; then printf '%s\n' "$n"; fi
}

# Las carpetas .prune-*-<pid> de releases/ (un borrado apartado que todavía no terminó, o que
# terminó mal): STALE:<carpeta>\t<KB>\t<alive|dead>. alive: el proceso que la borra sigue vivo.
macss_stale_prunes() {
    local app="$1" t pid kb state
    for t in "$app"/releases/.prune-*; do
        [ -d "$t" ] && [ ! -L "$t" ] || continue
        pid="$(macss_stale_pid "$t")"
        [ -n "$pid" ] || continue
        if [ -d "/proc/$pid" ]; then state=alive; else state=dead; fi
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

# Cuándo arrancó un proceso, en segundos epoch: el campo 22 de /proc/<pid>/stat (ticks desde el
# arranque del sistema) más btime de /proc/stat. El nombre del proceso va entre paréntesis y
# puede tener espacios: los campos se cuentan desde el último ')'.
macss_proc_start() {
    local stat rest btime tck
    local -a f
    stat="$(cat "/proc/$1/stat" 2>/dev/null)" || return 1
    rest="${stat##*) }"
    read -ra f <<< "$rest"
    btime="$(awk '$1 == "btime" { print $2 }' /proc/stat 2>/dev/null)"
    tck="$(getconf CLK_TCK 2>/dev/null)"
    [[ "$tck" =~ ^[0-9]+$ ]] && [ "$tck" -gt 0 ] || tck=100
    [[ "${f[19]:-}" =~ ^[0-9]+$ ]] && [[ "$btime" =~ ^[0-9]+$ ]] || return 1
    echo $(( btime + f[19] / tck ))
}

# macss_release_at <app> <epoch> <current>: los releases a los que pudo llevar <app>/current a un
# proceso que arrancó en <epoch>, uno por línea; nada si no se puede saber.
#   - Si arrancó después del último cambio de 'current' (la fecha del symlink: cada cambio lo
#     crea de nuevo), es el release actual.
#   - Si no, el historial: el 'hacia' del último cambio anterior al arranque. Las dos fechas son de
#     un segundo, y btime se redondea: un cambio a menos de 2 s del arranque aporta sus dos lados.
#   - Si el symlink cambió después del último cambio del historial (alguien movió 'current' a
#     mano) y el proceso arrancó después de ese último cambio, el historial no sabe qué había.
macss_release_at() {
    local app="$1" start="$2" cur="$3" switched ts act from to who e best='' last='' r
    local -a near=()
    switched="$(stat -c %Y "$app/current" 2>/dev/null)"
    if [[ "$switched" =~ ^[0-9]+$ ]] && [ "$start" -gt $((switched + 2)) ]; then
        printf '%s\n' "$cur"
        return 0
    fi
    [ -f "$app/.macss/history" ] || return 0
    while IFS=$'\t' read -r ts act from to who; do
        case "$act" in deploy|rollback|revert) ;; *) continue ;; esac
        e="$(date -u -d "$ts" +%s 2>/dev/null)" || continue
        last="$e"
        if [ "$e" -le $((start + 2)) ]; then best="$to"; fi
        if [ "$e" -ge $((start - 2)) ] && [ "$e" -le $((start + 2)) ]; then near+=("$from" "$to"); fi
    done < "$app/.macss/history"
    [ -n "$best" ] || return 0
    if [[ "$switched" =~ ^[0-9]+$ ]] && [ "$switched" -gt $((last + 2)) ] && [ "$start" -ge $((last - 2)) ]; then
        return 0
    fi
    for r in "$best" ${near[@]+"${near[@]}"}; do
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
    for pid in "${!via[@]}"; do
        start="$(macss_proc_start "$pid")" || continue
        mapfile -t rels < <(macss_release_at "$app" "$start" "$cur")
        if [ "${#rels[@]}" -eq 0 ]; then
            comm=''
            { read -r comm < "/proc/$pid/comm"; } 2>/dev/null
            echo "UNKNOWN:pid $pid (${comm//$'\t'/ }) arrancó por $app/current antes del último cambio de 'current' y el historial no dice qué release era; reinícielo o espere a que termine"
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
        if command -v timeout >/dev/null 2>&1; then tmo=(timeout "$MACSS_PM2_TIMEOUT"); fi
        list='[]'
        if [ "$alive" = 1 ]; then
            if ! command -v pm2 >/dev/null 2>&1; then
                echo "UNKNOWN:el daemon de pm2 corre y no se encontró el comando pm2"; exit 1
            fi
            list="$(${tmo[@]+"${tmo[@]}"} pm2 jlist 2>/dev/null 9>&-)"
            rc=$?
            if [ "$rc" -eq 124 ]; then echo "UNKNOWN:pm2 jlist no respondió en $MACSS_PM2_TIMEOUT s (¿daemon de pm2 colgado?)"; exit 1; fi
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
# systemd: WorkingDirectory y las rutas de ExecStart de la unidad de la app, si existe.
macss_inuse_systemd() {
    local root="$1" lit="$2" unit="$3" v tok r
    local -a toks
    [ -n "$unit" ] && command -v systemctl >/dev/null 2>&1 || return 0
    for v in WorkingDirectory ExecStart; do
        read -ra toks <<< "$(systemctl show -p "$v" --value "$unit" 2>/dev/null)"
        for tok in "${toks[@]}"; do
            tok="${tok#*=}"
            case "$tok" in /*) ;; *) continue ;; esac
            r="$(macss_release_of "$(readlink -f "$tok" 2>/dev/null)" "$root")"
            [ -n "$r" ] || r="$(macss_release_of "$tok" "$lit")"
            if [ -n "$r" ]; then printf 'INUSE:%s\tsystemd %s: %s\n' "$r" "$unit" "$v"; fi
        done
    done
}

# Qué releases usa algo que corre o que puede volver a arrancar: una línea
# INUSE:<release>\t<qué> por uso (procesos, pm2, systemd, y el release que contiene lo que sirve
# 'current' si 'current' no apunta exactamente a un release) y, al final, USAGE:ok si se pudo
# mirar todo o USAGE:unknown\t<por qué> si no. Sin USAGE:ok la retención no borra nada.
# Límite: los procesos de otros usuarios no se ven en /proc (salvo lo que declaran pm2 y systemd),
# ni lo que todavía no corre (una tarea de cron que arranca desde un release).
macss_releases_in_use() {
    local app="$1" unit="${2:-}" root pm2out procout why served
    root="$(readlink -f "$app/releases" 2>/dev/null)"
    if [ -z "$root" ] || [ ! -d "$root" ]; then echo "USAGE:ok"; return 0; fi
    pm2out="$(macss_inuse_pm2 "$root" "$app/releases")"
    procout="$(macss_inuse_procs "$root" "$app/releases" "$app")"
    {
        if [ -L "$app/current" ] && ! macss_current_exact "$app"; then
            served="$(macss_release_of "$(readlink -f "$app/current" 2>/dev/null)" "$root")"
            if [ -n "$served" ]; then printf "INUSE:%s\tlo sirve 'current'\n" "$served"; fi
        fi
        printf '%s\n' "$procout" | grep '^INUSE:' || true
        printf '%s\n' "$pm2out" | grep '^INUSE:' || true
        macss_inuse_systemd "$root" "$app/releases" "$unit"
    } | sort -u
    why="$(printf '%s\n%s\n' "$pm2out" "$procout" | sed -n 's/^UNKNOWN://p' | head -n 1)"
    if [ -n "$why" ]; then printf 'USAGE:unknown\t%s\n' "$why"; else echo "USAGE:ok"; fi
}
