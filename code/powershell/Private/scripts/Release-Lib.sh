#!/bin/bash
# Release-Lib.sh
# Funciones compartidas por los scripts que leen o mueven el symlink 'current' de una app
# desplegada como <app>/releases/<release> + <app>/current (ADR 0026). PowerShell antepone este
# archivo al script que lo usa: no se ejecuta solo.
#
# Historial: <app>/.macss/history, una línea por cada cambio de 'current', con 5 campos
# separados por tabuladores:
#   <fecha UTC ISO 8601>  <acción>  <desde>  <hacia>  <quién>
# acción: deploy | rollback | revert (la vuelta automática de un rollback que no verificó)
#         | prune (un release borrado por la retención, ADR 0033: no cambia 'current').
# desde:  el release que servía 'current' antes del cambio, o '-' si no había ninguno. En una
#         línea prune, el release borrado; 'hacia' es '-'.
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
# salta y cuenta el anterior. Las líneas prune no mueven 'current': no cuentan.
macss_history_previous() {
    local app="$1" cur
    cur="$(macss_current_release "$app")"
    [ -f "$app/.macss/history" ] || return 0
    awk -F'\t' -v cur="$cur" '
        $2 == "prune" { next }
        { n++; to[n] = $4; from[n] = $3 }
        END {
            for (i = n; i >= 1; i--) {
                if (to[i] != cur) exit
                if (from[i] != cur && from[i] != "-") { print from[i]; exit }
            }
        }' "$app/.macss/history"
}

# ─── Retención de releases (releases.keep, ADR 0033) ─────────────────────────────────────────

# El único nombre de release que la retención acepta borrar: el que escribe el módulo
# (v1.2.3+abc1234, v1.2.3-rc.1+abc1234-dirty). Un nombre que no lo cumple no se toca nunca.
macss_valid_release_name() {
    [ "${#1}" -le 200 ] && [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]]
}

# macss_release_of <ruta> <raíz de releases>: el release que contiene la ruta, o nada.
macss_release_of() {
    local rest
    case "$1" in
        "$2"/*) rest="${1#"$2"/}"; printf '%s\n' "${rest%%/*}" ;;
    esac
}

# Una línea INUSE: por proceso. Solo el pid y su nombre (comm): nunca la línea de comando ni el
# entorno, que pueden llevar secretos.
macss_inuse_line() {
    local comm=''
    [ -n "$2" ] || return 0
    { read -r comm < "/proc/$1/comm"; } 2>/dev/null
    printf 'INUSE:%s\tpid %s (%s): %s\n' "$2" "$1" "${comm//$'\t'/ }" "$3"
}

# Los procesos que este usuario puede ver en /proc. El kernel da cwd, exe, los archivos abiertos
# (un log, una base SQLite) y los mapeados (un módulo nativo .node, una biblioteca) con la ruta ya
# resuelta, así que se comparan con la raíz resuelta de releases/. En la línea de comando se
# miran las rutas absolutas, escritas bajo releases/ (resuelta o tal cual).
macss_inuse_procs() {
    local root="$1" lit="$2" pat path target pid what rest line f arg
    local -a argv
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
        for arg in "${argv[@]}"; do
            case "$arg" in
                "$root"/*) rest="${arg#"$root"/}" ;;
                "$lit"/*)  rest="${arg#"$lit"/}" ;;
                *) continue ;;
            esac
            macss_inuse_line "$pid" "${rest%%/*}" 'línea de comando'
        done
    done
}

# pm2: los procesos registrados, corran o no (un 'pm2 restart' o 'pm2 resurrect' los vuelve a
# arrancar desde ahí, #110): pm_cwd y pm_exec_path del daemon (pm2 jlist, solo si ya corre: no
# se arranca uno para mirar) y del dump que usa 'pm2 resurrect'. La lista de pm2 trae el entorno
# de cada proceso; node la lee y solo saca esas dos rutas. Si hay algo que leer y no se puede,
# la última línea es UNKNOWN:<por qué> y el código es 1.
macss_inuse_pm2() {
    local root="$1" lit="$2" home="${PM2_HOME:-$HOME/.pm2}" alive=0 dump='' pid=''
    [ -d "$home" ] || return 0
    # pm2.pid no termina en salto de línea: con read se perdería; $(...) lo lee entero.
    pid="$(cat "$home/pm2.pid" 2>/dev/null)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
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
        list='[]'
        if [ "$alive" = 1 ]; then
            if ! command -v pm2 >/dev/null 2>&1; then
                echo "UNKNOWN:el daemon de pm2 corre y no se encontró el comando pm2"; exit 1
            fi
            if ! list="$(pm2 jlist 2>/dev/null)"; then echo "UNKNOWN:pm2 jlist falló"; exit 1; fi
        fi
        printf '%s' "$list" | node -e '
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
            });' "$root" "$lit" "$dump" || { echo "UNKNOWN:no se pudo leer la lista de pm2 ($home)"; exit 1; }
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
# INUSE:<release>\t<qué> por uso (procesos, pm2, systemd) y, al final, USAGE:ok si se pudo
# mirar todo o USAGE:unknown\t<por qué> si no. Sin USAGE:ok la retención no borra nada.
# Límite: los procesos de otros usuarios no se ven en /proc (salvo lo que declaran pm2 y systemd).
macss_releases_in_use() {
    local app="$1" unit="${2:-}" root pm2out why
    root="$(readlink -f "$app/releases" 2>/dev/null)"
    if [ -z "$root" ] || [ ! -d "$root" ]; then echo "USAGE:ok"; return 0; fi
    pm2out="$(macss_inuse_pm2 "$root" "$app/releases")"
    {
        macss_inuse_procs "$root" "$app/releases"
        printf '%s\n' "$pm2out" | grep '^INUSE:' || true
        macss_inuse_systemd "$root" "$app/releases" "$unit"
    } | sort -u
    why="$(printf '%s\n' "$pm2out" | sed -n 's/^UNKNOWN://p' | head -n 1)"
    if [ -n "$why" ]; then printf 'USAGE:unknown\t%s\n' "$why"; else echo "USAGE:ok"; fi
}
