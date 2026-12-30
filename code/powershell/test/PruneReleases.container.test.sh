#!/usr/bin/env bash
# Prueba de comportamiento de la retención de releases en el servidor (ADR 0033): el sondeo de
# uso (List-Releases.sh con __USAGE__=1, macss_releases_in_use) y el borrado
# (Prune-Releases.sh), con carpetas reales, procesos que corren desde releases viejos, pm2 y el
# bloqueo, en un contenedor limpio y como un usuario sin privilegios.
#
#   1. el sondeo: 7 columnas en REL (la última vez que fue current), USAGE:ok y nada en uso
#   2. un proceso con su directorio de trabajo, un archivo abierto o una ruta en su línea de
#      comando dentro de un release: INUSE de ese release, sin la línea de comando ni el entorno
#   3. pm2: un proceso registrado y detenido, y el dump de 'pm2 resurrect' con el daemon apagado
#   4. el borrado: se borran solo los no protegidos; los que están en uso, current, previous y el
#      recién desplegado quedan (KEPT); cada borrado queda en el historial y previous no cambia
#   5. un symlink dentro del release que apunta a shared/ no arrastra shared/
#   6. nombres que el módulo no escribe y un release que es un symlink no se tocan
#   7. con el bloqueo tomado (75) o con 'current' cambiado (3) no se borra nada
#   8. sin poder leer la lista de pm2 (no hay node) no se borra nada (6)
#   9. un release que no se puede borrar: FAILED, código 5, los demás se borran igual
#  10. 'current' que no apunta exactamente a releases/<release> (una cadena de symlinks o una
#      subcarpeta): el sondeo lo dice, protege el release que se sirve y el borrado no toca nada (4)
#  11. un daemon de pm2 que no responde: el sondeo se rinde a tiempo (no borra nada) y suelta el
#      bloqueo; un pm2.pid viejo que ahora es otro proceso no hace arrancar un daemon
#  12. el bloqueo se suelta antes del rm: con un rm lento, un rollback ya puede tomar el bloqueo
#  13. el historial no cambia: los borrados van a .macss/prune.log (los módulos anteriores leen
#      previous del historial y una línea nueva ahí los confundiría)
#  14. un proceso que arrancó por <app>/current/... con el directorio de trabajo fuera del release,
#      y después 'current' se movió: protege el release que era current cuando arrancó
#  15. carpetas .prune-* de un borrado que no terminó: el sondeo las lista; el borrado barre las de
#      un proceso que ya no existe (o cuyo pid es ahora otro proceso), deja las de uno que sigue
#      vivo, no toca las que no registra prune.log ni las que no tienen la forma del módulo, y una
#      vieja del mismo release que se borra ahora no choca con él
#  16. la hora del servidor: el release de un proceso que arrancó por current/ sale de los ticks
#      que el historial guarda en cada cambio, no de la fecha del symlink (cp -a, touch -h) ni de
#      las fechas (un salto de hora hacia adelante o hacia atrás). Un cambio sin ticks (de un
#      módulo anterior) no se ubica por su fecha: si no hay un cambio de otro arranque después de
#      él, no se sabe y no se borra nada. Un cambio de otro arranque es anterior
#  17. un pm2 o un systemctl que ignoran SIGTERM: timeout -k los mata y el bloqueo se suelta
#
# Uso: bash PruneReleases.container.test.sh [ruta-a-Private/scripts]
# Requiere: docker (y red para npm install -g pm2).
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="node:22-bookworm-slim"
NAME="macss-prune-test-${MACSS_TEST_TAG:-$$}"
echo "Scripts dir: $SCRIPTS_DIR"

docker run -i --rm --name "$NAME" -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -s <<'CONTAINER'
set -uo pipefail
npm install -g pm2 >/dev/null 2>&1 || { echo "FAIL: npm install -g pm2"; exit 1; }
useradd -m -s /bin/bash dep

FAILS=0
check() { # $1 descripción  $2 condición (0 = ok)
    if [ "$2" -eq 0 ]; then echo "  ok: $1"; else echo "  FAIL: $1"; echo "        código: ${RC:-}; salida:"; printf '%s\n' "${OUT:-}" | sed 's/^/          /'; FAILS=$((FAILS + 1)); fi
}
has() { printf '%s\n' "$OUT" | grep -qF -- "$1"; }

A=/opt/app/demo
mk() { # $1 release  $2 fecha: completo (RELEASE y el entrypoint), del usuario dep
    mkdir -p "$A/releases/$1/dist"
    printf 'release=%s\nversion=1.0.0\n' "$1" > "$A/releases/$1/RELEASE"
    echo 'x' > "$A/releases/$1/dist/main.js"
    head -c 4096 /dev/zero > "$A/releases/$1/dist/blob"
}
# La imagen slim no trae procps (ni pkill): se terminan todos los procesos de dep, pm2 incluido.
stop_dep() { su - dep -c 'kill -9 -1' >/dev/null 2>&1 || true; sleep 1; }
reset() {
    stop_dep
    rm -rf "$A"; mkdir -p "$A/.macss" "$A/shared"
    echo 'PORT=3000' > "$A/shared/.env"
    for r in v1 v2 v3 v4 v5 v6; do mk "$r"; done
    ln -s "$A/shared/.env" "$A/releases/v1/.env"
    ln -sfn "$A/releases/v6" "$A/current"
    {
        printf '2026-12-01T10:00:00Z\tdeploy\t-\tv1\tt@ctr\n'
        printf '2026-12-02T10:00:00Z\tdeploy\tv1\tv2\tt@ctr\n'
        printf '2026-12-03T10:00:00Z\tdeploy\tv2\tv3\tt@ctr\n'
        printf '2026-12-04T10:00:00Z\tdeploy\tv3\tv4\tt@ctr\n'
        printf '2026-12-05T10:00:00Z\tdeploy\tv4\tv5\tt@ctr\n'
        printf '2026-12-06T10:00:00Z\tdeploy\tv5\tv6\tt@ctr\n'
    } > "$A/.macss/history"
    chown -R dep:dep /opt/app
}
# Arma el script como Get-ReleaseScript (Release-Lib.sh, el chequeo y el script) y lo corre como dep.
probe() {
    { cat /scripts/Release-Lib.sh; echo; cat /scripts/ReleaseCheck-NodeApi.sh; echo; cat /scripts/List-Releases.sh; } |
        sed -e "s#__APP_DIR__#$A#g" -e 's#__ENTRYPOINT__#dist/main.js#g' -e 's#__USAGE__#1#g' -e 's#__UNIT__#demo#g' > /tmp/probe.sh
    chmod 644 /tmp/probe.sh
    OUT="$(su - dep -c "${1:-} bash /tmp/probe.sh" 2>&1)"; RC=$?
}
prune() { # $1 releases  $2 expected current  [$3 protect]  [$4 prefijo del comando]
    { cat /scripts/Release-Lib.sh; echo; cat /scripts/Prune-Releases.sh; } |
        sed -e "s#__APP_DIR__#$A#g" -e "s#__RELEASES__#$1#g" -e "s#__EXPECTED_CURRENT__#$2#g" \
            -e "s#__PROTECT__#${3:-}#g" -e 's#__UNIT__#demo#g' -e 's#__ACTOR__#t@ctr#g' > /tmp/prune.sh
    chmod 644 /tmp/prune.sh
    OUT="$(su - dep -c "${4:-} bash /tmp/prune.sh" 2>&1)"; RC=$?
}
as_dep_bg() { su - dep -c "$1" >/dev/null 2>&1 & }
# Un cambio de current como lo hacen los scripts del módulo: symlink nuevo, mv -T y una línea en el
# historial con macss_history_append (con boot_id:ticks).
sw() { # $1 desde  $2 hacia  $3 acción
    ln -sfn "$A/releases/$2" "$A/current.tmp"; mv -T "$A/current.tmp" "$A/current"; chown -h dep:dep "$A/current"
    bash -c ". /scripts/Release-Lib.sh; macss_history_append $A $3 $1 $2 t@ctr"
}
# Corre todas las fechas del historial: lo mismo que un salto de hora de -($1) después de escribirlas.
shift_history() { # $1 ej. '-1 hour'
    awk -F'\t' -v OFS='\t' -v d="$1" '{ c = "date -u -d \"" $1 " " d "\" +%Y-%m-%dT%H:%M:%SZ"; c | getline t; close(c); $1 = t; print }' \
        "$A/.macss/history" > /tmp/h.shift && cat /tmp/h.shift > "$A/.macss/history"
}
pstart() { awk '{ sub(/.*\) /, ""); print $20 }' "/proc/$1/stat"; }

echo "==> 1. sondeo sin nada en uso"
reset
probe
check "1. USAGE:ok es la última línea" "$([ "$(printf '%s\n' "$OUT" | tail -n 1)" = 'USAGE:ok' ]; echo $?)"
check "1. ningún INUSE" "$(! has 'INUSE:'; echo $?)"
check "1. REL trae 7 columnas, la última es la del historial" \
    "$(printf '%s\n' "$OUT" | grep -q "^REL:v3	2026-12-03T10:00:00Z	history	[0-9]*	1.0.0	ok	2026-12-03T10:00:00Z$"; echo $?)"

echo "==> 2. procesos que usan releases viejos"
reset
as_dep_bg "cd $A/releases/v1 && MY_SECRET=topsecret123 exec sleep 301"
as_dep_bg "exec 3>>$A/releases/v2/app.log; cd /; exec sleep 302"
as_dep_bg "cd /; sh -c 'sleep 303; :' $A/releases/v3/bin/worker --token=topsecret456"
sleep 1
probe
check "2. el directorio de trabajo en v1" "$(has 'INUSE:v1	pid' && printf '%s\n' "$OUT" | grep -q '^INUSE:v1	pid [0-9]* (sleep): directorio de trabajo$'; echo $?)"
check "2. un archivo abierto en v2" "$(printf '%s\n' "$OUT" | grep -q '^INUSE:v2	pid [0-9]* (sleep): archivo abierto$'; echo $?)"
check "2. una ruta de la línea de comando en v3" "$(printf '%s\n' "$OUT" | grep -q '^INUSE:v3	pid [0-9]* (sh): línea de comando$'; echo $?)"
check "2. ni el entorno ni la línea de comando salen en la salida" "$(! has 'topsecret'; echo $?)"
check "2. USAGE:ok" "$([ "$(printf '%s\n' "$OUT" | tail -n 1)" = 'USAGE:ok' ]; echo $?)"

echo "==> 4. el borrado protege lo que está en uso, current, previous y el recién desplegado"
prune "v1 v2 v3 v4 v5 v6" v6 v4
check "4. código 0" "$([ "$RC" -eq 0 ]; echo $?)"
check "4. v1, v2 y v3 en uso: KEPT" "$(has 'KEPT:v1	en uso: pid' && has 'KEPT:v2	en uso: pid' && has 'KEPT:v3	en uso: pid'; echo $?)"
check "4. v4 recién desplegado, v5 previous, v6 current: KEPT" "$(has 'KEPT:v4	recién desplegado' && has 'KEPT:v5	es previous' && has 'KEPT:v6	es current'; echo $?)"
stop_dep
prune "v1 v2 v3" v6
check "4. sin los procesos, v1..v3 se borran: PRUNED" "$(has 'PRUNED:v1' && has 'PRUNED:v2' && has 'PRUNED:v3' && [ "$RC" -eq 0 ]; echo $?)"
check "4. las carpetas ya no están y no queda ninguna .prune-*" "$([ ! -e $A/releases/v1 ] && [ ! -e $A/releases/v3 ] && [ -z "$(ls -A $A/releases | grep '^\.prune' || true)" ]; echo $?)"
check "4. v4, v5 y v6 siguen" "$([ -d $A/releases/v4 ] && [ -d $A/releases/v5 ] && [ -d $A/releases/v6 ]; echo $?)"
check "4. prune.log registra cada borrado: prune, el release, la carpeta apartada" \
    "$([ "$(grep -cE "	prune	(v[123])	\.prune-\1-[0-9]+-[0-9]+	t@ctr$" $A/.macss/prune.log)" -eq 3 ]; echo $?)"
check "4. previous sigue siendo v5" \
    "$([ "$(bash -c ". /scripts/Release-Lib.sh; macss_history_previous $A")" = v5 ]; echo $?)"
check "5. el symlink a shared/.env de v1 no arrastró shared/" "$([ -s $A/shared/.env ]; echo $?)"
prune "v1" v6
check "4. un release que ya no existe: GONE y código 0" "$(has 'GONE:v1' && [ "$RC" -eq 0 ]; echo $?)"

echo "==> 3. pm2"
reset
su - dep -c "cd / && pm2 ping >/dev/null && cd $A/releases/v2 && MY_SECRET=topsecret789 pm2 start /bin/sleep --name pinned -- 600 >/dev/null && pm2 stop pinned >/dev/null"
probe
check "3. un proceso de pm2 detenido con pm_cwd en v2: INUSE v2" "$(has 'INUSE:v2	pm2 pinned: pm_cwd'; echo $?)"
check "3. el entorno de pm2 no sale" "$(! has 'topsecret'; echo $?)"
su - dep -c "pm2 save >/dev/null 2>&1; pm2 kill >/dev/null 2>&1"
probe
check "3. con el daemon apagado, el dump de pm2 resurrect sigue protegiendo v2" "$(has 'INUSE:v2	pm2 pinned: pm_cwd (dump de pm2 resurrect)'; echo $?)"
check "3. y el sondeo no arrancó un daemon" "$([ ! -s /home/dep/.pm2/pm2.pid ] || ! kill -0 "$(cat /home/dep/.pm2/pm2.pid)" 2>/dev/null; echo $?)"
prune "v1 v2 v3" v6
check "3. el borrado deja v2 (pm2) y borra v1 y v3" "$(has 'KEPT:v2	en uso: pm2 pinned' && has 'PRUNED:v1' && has 'PRUNED:v3'; echo $?)"

echo "==> 8. sin node para leer la lista de pm2"
prune "v4" v6 "" "PATH=/usr/bin:/bin"
check "8. código 6 y no borró nada" "$([ "$RC" -eq 6 ] && [ -d $A/releases/v4 ] && has 'no se pudo saber'; echo $?)"
rm -rf /home/dep/.pm2

echo "==> 6. nombres raros y symlinks"
reset
mkdir -p /tmp/victim && echo keep > /tmp/victim/file && chown -R dep /tmp/victim
ln -s /tmp/victim "$A/releases/v9link"; chown -h dep:dep "$A/releases/v9link"
mkdir -p "$A/releases/backup_2024"; chown dep:dep "$A/releases/backup_2024"
prune '../../tmp/victim v9link -rf v* backup_2024' v6
check "6. un nombre con '..', '-rf' o un comodín: KEPT no es un nombre de release del módulo" "$(has 'KEPT:../../tmp/victim	no es un nombre de release del módulo' && has 'KEPT:-rf	no es un nombre de release del módulo' && has 'KEPT:v*	no es un nombre de release del módulo'; echo $?)"
check "6. una carpeta que el módulo no escribe (backup_2024): KEPT y sigue ahí" "$(has 'KEPT:backup_2024	no es un nombre de release del módulo' && [ -d $A/releases/backup_2024 ]; echo $?)"
check "6. un release que es un symlink: KEPT" "$(has 'KEPT:v9link	es un symlink'; echo $?)"
check "6. lo que apuntaba sigue ahí" "$([ -s /tmp/victim/file ] && [ -d $A/releases/v1 ]; echo $?)"

echo "==> 7. bloqueo y current cambiado"
reset
su - dep -c "flock -n $A/.macss/lock sleep 20" >/dev/null 2>&1 &
HOLDER=$!
sleep 2
prune "v1 v2" v6
stop_dep; wait "$HOLDER" 2>/dev/null
check "7. con el bloqueo tomado: código 75 y no borró nada" "$([ "$RC" -eq 75 ] && has 'otra operación' && ! has 'Permission denied' && [ -d $A/releases/v1 ] && [ -d $A/releases/v2 ]; echo $?)"
prune "v1 v2" v5
check "7. 'current' no es el que vio el sondeo: código 3 y no borró nada" "$([ "$RC" -eq 3 ] && [ -d $A/releases/v1 ]; echo $?)"
check "7. nada en prune.log" "$([ ! -s $A/.macss/prune.log ]; echo $?)"

echo "==> 9. un release que no se puede borrar"
reset
mkdir -p "$A/releases/v2/locked" && touch "$A/releases/v2/locked/f" && chown -R root:root "$A/releases/v2/locked" && chmod 755 "$A/releases/v2/locked"
prune "v1 v2 v3" v6
check "9. código 5" "$([ "$RC" -eq 5 ]; echo $?)"
check "9. FAILED:v2 dice dónde quedó" "$(printf '%s\n' "$OUT" | grep -q "^FAILED:v2	quedó a medio borrar en $A/releases/.prune-v2-"; echo $?)"
check "9. v1 y v3 se borraron igual" "$(has 'PRUNED:v1' && has 'PRUNED:v3' && [ ! -e $A/releases/v1 ]; echo $?)"
check "9. v2 ya no aparece como release (no se puede volver a uno a medias)" "$([ ! -e $A/releases/v2 ]; echo $?)"

echo "==> 10. 'current' que no apunta exactamente a un release"
reset
ln -sfn "$A/releases/v6" "$A/live"; ln -sfn "$A/live" "$A/current"; chown -h dep:dep "$A/live" "$A/current"
probe
check "10. current -> live -> v6: el sondeo dice que current no es un release" "$(has "CURRENTPATH:bad	$A/releases/v6"; echo $?)"
check "10. y protege el release que se sirve" "$(has "INUSE:v6	lo sirve 'current'"; echo $?)"
prune "v5 v6" live
check "10. el borrado no toca nada: código 4" "$([ "$RC" -eq 4 ] && has 'no apunta a un release' && [ -d $A/releases/v5 ] && [ -d $A/releases/v6 ] && [ -e $A/current/dist/main.js ]; echo $?)"
ln -sfn "$A/releases/v6/dist" "$A/current"; chown -h dep:dep "$A/current"
probe
check "10. current -> v6/dist: CURRENTPATH:bad e INUSE v6" "$(has "CURRENTPATH:bad	$A/releases/v6/dist" && has "INUSE:v6	lo sirve 'current'"; echo $?)"
prune "v5 v6" dist
check "10. current -> v6/dist: código 4 y no borró nada" "$([ "$RC" -eq 4 ] && [ -d $A/releases/v5 ] && [ -d $A/releases/v6 ]; echo $?)"
ln -sfn "$A/releases/v6" "$A/current"; chown -h dep:dep "$A/current"
probe
check "10. current -> releases/v6: CURRENTPATH:ok" "$(has 'CURRENTPATH:ok'; echo $?)"

echo "==> 11. pm2 que no responde y pm2.pid viejo"
reset
mkdir -p /home/dep/.pm2 /home/dep/fakebin
printf '#!/bin/sh\nexec sleep 1000\n' > /home/dep/fakebin/pm2; chmod +x /home/dep/fakebin/pm2
chown -R dep:dep /home/dep
# Un "daemon" con el título de pm2 (como lo ve /proc) que nunca contesta.
su - dep -c 'nohup bash -c "exec -a \"PM2 v5.3.0: God Daemon (/home/dep/.pm2)\" sleep 1000" >/dev/null 2>&1 & printf %s $! > ~/.pm2/pm2.pid'
sleep 1
T0=$(date +%s)
prune "v1" v6 "" "MACSS_PM2_TIMEOUT=3 PATH=/home/dep/fakebin:/usr/local/bin:/usr/bin:/bin"
T1=$(date +%s)
check "11. pm2 jlist colgado: se rinde (código 6) y no borra nada" "$([ "$RC" -eq 6 ] && has 'pm2' && [ -d $A/releases/v1 ]; echo $?)"
check "11. termina en segundos, no espera a pm2" "$([ $((T1 - T0)) -lt 15 ]; echo $?)"
check "11. y suelta el bloqueo" "$(su - dep -c "flock -n $A/.macss/lock true"; echo $?)"
stop_dep; rm -rf /home/dep/.pm2 /home/dep/fakebin
mkdir -p /home/dep/.pm2; chown dep:dep /home/dep/.pm2
su - dep -c 'nohup sleep 1000 >/dev/null 2>&1 & printf %s $! > ~/.pm2/pm2.pid'
sleep 1
probe
check "11. pm2.pid de otro proceso: USAGE:ok sin preguntarle a pm2" "$([ "$(printf '%s\n' "$OUT" | tail -n 1)" = 'USAGE:ok' ]; echo $?)"
check "11. y no arrancó un daemon de pm2" "$(! grep -qs 'God Daemon' /proc/[0-9]*/cmdline; echo $?)"
stop_dep; rm -rf /home/dep/.pm2

echo "==> 12. el bloqueo se suelta antes del rm"
reset
mkdir -p /home/dep/slowbin
printf '#!/bin/sh\nsleep 6\nexec /bin/rm "$@"\n' > /home/dep/slowbin/rm; chmod +x /home/dep/slowbin/rm
chown -R dep:dep /home/dep/slowbin
( prune "v1" v6 "" "PATH=/home/dep/slowbin:/usr/local/bin:/usr/bin:/bin"; printf '%s\n%s\n' "$RC" "$OUT" > /tmp/slow.out ) &
SLOW=$!
sleep 3
check "12. durante el rm el bloqueo está libre" "$(su - dep -c "flock -n $A/.macss/lock true"; echo $?)"
check "12. v1 ya no está en releases/ (se apartó como .prune-v1-*)" "$([ ! -e $A/releases/v1 ] && ls -A $A/releases | grep -q '^\.prune-v1-'; echo $?)"
check "12. el borrado ya quedó en prune.log" "$(grep -q '	prune	v1	' $A/.macss/prune.log; echo $?)"
wait "$SLOW"
OUT="$(tail -n +2 /tmp/slow.out)"; RC="$(head -n 1 /tmp/slow.out)"
check "12. al terminar: PRUNED:v1, código 0 y sin .prune-*" "$(has 'PRUNED:v1' && [ "$RC" -eq 0 ] && ! ls -A $A/releases | grep -q '^\.prune'; echo $?)"
rm -rf /home/dep/slowbin

echo "==> 13. el historial no cambia"
reset
before="$(cat $A/.macss/history)"
prune "v1 v2" v6
check "13. borró v1 y v2" "$(has 'PRUNED:v1' && has 'PRUNED:v2'; echo $?)"
check "13. el historial queda igual, byte a byte" "$([ "$(cat $A/.macss/history)" = "$before" ]; echo $?)"
check "13. prune.log: fecha, prune, release, carpeta apartada, quién" \
    "$(grep -qE "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z	prune	v1	\.prune-v1-[0-9]+-[0-9]+	t@ctr$" $A/.macss/prune.log; echo $?)"
probe
check "13. el sondeo sigue viendo previous v5" "$(has 'PREVIOUS:v5'; echo $?)"

echo "==> 14. un proceso que arrancó por current/ y después current se movió"
reset
sw v6 v3 rollback
sleep 3
as_dep_bg "cd / && exec sh -c 'sleep 600; :' $A/current/dist/main.js"
sleep 4
# Dos cambios después de que arrancó: v3 deja de ser previous (v5 lo es) y solo lo protege el uso.
sw v3 v5 deploy; sw v5 v6 deploy
probe
check "14. INUSE v3: arrancó cuando current era v3" "$(printf '%s\n' "$OUT" | grep -q '^INUSE:v3	pid [0-9]* (sh): .*current'; echo $?)"
check "14. USAGE:ok" "$([ "$(printf '%s\n' "$OUT" | tail -n 1)" = 'USAGE:ok' ]; echo $?)"
prune "v1 v3" v6
check "14. el borrado deja v3 y borra v1" "$(has 'KEPT:v3	en uso' && has 'PRUNED:v1' && [ -d $A/releases/v3 ]; echo $?)"
stop_dep
# Sin historial que diga qué era current cuando arrancó: no se sabe, no se borra nada.
reset
ln -sfn "$A/releases/v3" "$A/current"; chown -h dep:dep "$A/current"
: > "$A/.macss/history"
as_dep_bg "cd / && exec sh -c 'sleep 600; :' $A/current/dist/main.js"
sleep 4
ln -sfn "$A/releases/v6" "$A/current"; chown -h dep:dep "$A/current"
probe
check "14. sin historial: USAGE:unknown que nombra el pid" "$(printf '%s\n' "$OUT" | tail -n 1 | grep -q '^USAGE:unknown	.*pid [0-9]*'; echo $?)"
stop_dep
# 'current' movido a mano (sin línea en el historial) después de que arrancó: tampoco se sabe.
reset
ln -sfn "$A/releases/v3" "$A/current"; chown -h dep:dep "$A/current"
as_dep_bg "cd / && exec sh -c 'sleep 600; :' $A/current/dist/main.js"
sleep 1
ln -sfn "$A/releases/v6" "$A/current"; chown -h dep:dep "$A/current"
probe
check "14. current movido a mano después del arranque: USAGE:unknown" "$(printf '%s\n' "$OUT" | tail -n 1 | grep -q '^USAGE:unknown	.*pid [0-9]*'; echo $?)"
prune "v3" v6
check "14. y el borrado no toca v3 (código 6)" "$([ "$RC" -eq 6 ] && [ -d $A/releases/v3 ]; echo $?)"
stop_dep
# Arrancó después del último cambio de current (con ticks en el historial): es el release actual.
reset
sw v5 v6 deploy
sleep 4
as_dep_bg "cd / && exec sh -c 'sleep 600; :' $A/current/dist/main.js"
sleep 1
probe
check "14. arrancó después del último cambio: INUSE v6 y USAGE:ok" "$(printf '%s\n' "$OUT" | grep -q '^INUSE:v6	pid [0-9]* (sh): ' && [ "$(printf '%s\n' "$OUT" | tail -n 1)" = 'USAGE:ok' ]; echo $?)"
stop_dep

echo "==> 15. carpetas .prune-* que quedaron"
reset
DEAD=3999999
[ ! -d /proc/$DEAD ] && [ ! -d /proc/3999998 ] || { echo "FAIL: el pid $DEAD existe"; exit 1; }
su - dep -c 'nohup sleep 600 >/dev/null 2>&1 & printf %s $! > /tmp/live.pid'
sleep 1
LIVE="$(cat /tmp/live.pid)"; LSTART="$(pstart "$LIVE")"
log() { printf '2026-12-07T10:00:00Z\tprune\t%s\t%s\tt@ctr\n' "$1" "$2" >> "$A/.macss/prune.log"; }
mv "$A/releases/v1" "$A/releases/.prune-v1-$DEAD-100";       log v1 ".prune-v1-$DEAD-100"
mv "$A/releases/v2" "$A/releases/.prune-v2-$LIVE-$LSTART";   log v2 ".prune-v2-$LIVE-$LSTART"
# El pid vivo, pero arrancado en otro momento: es otro proceso con un pid reutilizado.
mkdir -p "$A/releases/.prune-v3-$LIVE-1/x";                  log v3 ".prune-v3-$LIVE-1"
# Una vieja del mismo release que se borra ahora (v4).
mkdir -p "$A/releases/.prune-v4-$DEAD-200/y";                log v4 ".prune-v4-$DEAD-200"
# Hechas a mano: no tienen la forma del módulo, o no figuran en prune.log.
mkdir -p "$A/releases/.prune-handmade-backup-3999998/data"; echo important > "$A/releases/.prune-handmade-backup-3999998/data/f"
mkdir -p "$A/releases/.prune-v2-3999998-5/data"
chown -R dep:dep /opt/app
probe
check "15. el sondeo lista las de la retención, con su tamaño y si su borrado sigue vivo" \
    "$(printf '%s\n' "$OUT" | grep -q "^STALE:.prune-v1-$DEAD-100	[0-9]*	dead$" &&
       printf '%s\n' "$OUT" | grep -q "^STALE:.prune-v2-$LIVE-$LSTART	[0-9]*	alive$" &&
       printf '%s\n' "$OUT" | grep -q "^STALE:.prune-v3-$LIVE-1	[0-9]*	dead$"; echo $?)"
check "15. no lista las hechas a mano" "$(! has 'handmade' && ! has '.prune-v2-3999998'; echo $?)"
prune "v4" v6
check "15. barre la del proceso muerto y la del pid reutilizado: SWEPT" \
    "$(has "SWEPT:.prune-v1-$DEAD-100" && has "SWEPT:.prune-v3-$LIVE-1" && [ ! -e "$A/releases/.prune-v1-$DEAD-100" ] && [ ! -e "$A/releases/.prune-v3-$LIVE-1" ]; echo $?)"
check "15. una vieja de v4 y el borrado de v4 en la misma corrida: los dos, código 0" \
    "$(has "SWEPT:.prune-v4-$DEAD-200" && has 'PRUNED:v4' && [ "$RC" -eq 0 ]; echo $?)"
check "15. deja la de un borrado que sigue vivo" "$(! has ".prune-v2-$LIVE" && [ -d "$A/releases/.prune-v2-$LIVE-$LSTART" ]; echo $?)"
check "15. no toca las hechas a mano" \
    "$([ -s "$A/releases/.prune-handmade-backup-3999998/data/f" ] && [ -d "$A/releases/.prune-v2-3999998-5/data" ]; echo $?)"
check "15. quedan solo esas tres .prune-*" "$([ "$(ls -A $A/releases | grep -c '^\.prune')" -eq 3 ]; echo $?)"
check "15. prune.log registra el barrido con el nombre adoptado" \
    "$(grep -qE "	sweep	\.prune-v1-$DEAD-100	\.prune-v1-s$DEAD-[0-9]+-[0-9]+	t@ctr$" $A/.macss/prune.log; echo $?)"
stop_dep

echo "==> 16. la hora del servidor"
for d in 1970-01-01T00:00:00Z 2000-02-29T12:34:56Z 2024-03-01T00:00:01Z 2026-12-31T23:59:59Z 2100-03-01T00:00:00Z; do
    got="$(bash -c ". /scripts/Release-Lib.sh; macss_iso_epoch $d && echo \$REPLY")"
    check "16. fecha a epoch sin date: $d" "$([ "$got" = "$(date -u -d "$d" +%s)" ]; echo $?)"
done
check "16. el historial guarda boot_id:ticks" "$(reset; sw v5 v6 deploy; tail -n 1 $A/.macss/history | grep -qE "	t@ctr	$(cat /proc/sys/kernel/random/boot_id):[0-9]+$"; echo $?)"
check "16. y el previous del módulo anterior lo sigue leyendo" \
    "$([ "$(bash -c ". /scripts/Release-Lib.sh; macss_history_previous $A")" = v5 ]; echo $?)"
# Un proceso que arrancó por current/ cuando era v3, y después dos cambios (con ticks).
start_on_v3() {
    reset
    sw v6 v3 rollback
    sleep 3
    as_dep_bg "cd / && exec sh -c 'sleep 600; :' $A/current/dist/main.js"
    sleep 4
    sw v3 v4 deploy; sleep 3; sw v4 v6 deploy; sleep 3
}
inuse_v3() { printf '%s\n' "$OUT" | grep -q '^INUSE:v3	pid [0-9]* (sh): .*current' && [ "$(printf '%s\n' "$OUT" | tail -n 1)" = 'USAGE:ok' ]; }
start_on_v3; touch -h -d '-1 hour' "$A/current"; probe
check "16. symlink con fecha vieja (cp -a, rsync -a, touch -h): sigue siendo v3" "$(inuse_v3; echo $?)"
prune "v3" v6
check "16. y el borrado no lo toca" "$(has 'KEPT:v3	en uso' && [ -d $A/releases/v3 ]; echo $?)"
stop_dep
start_on_v3; shift_history '-1 hour'; touch -h -d '-1 hour' "$A/current"; probe
check "16. salto de hora de +1 h después de los cambios: sigue siendo v3 (por los ticks)" "$(inuse_v3; echo $?)"
stop_dep
# El mismo salto, con el historial anterior sin ticks (escrito por un módulo anterior).
reset
ln -sfn "$A/releases/v3" "$A/current"; chown -h dep:dep "$A/current"
printf '%s\trollback\tv6\tv3\tt@ctr\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$A/.macss/history"
as_dep_bg "cd / && exec sh -c 'sleep 600; :' $A/current/dist/main.js"
sleep 4
sw v3 v6 deploy; sleep 1
shift_history '-1 hour'; touch -h -d '-1 hour' "$A/current"; probe
check "16. salto de hora y cambios sin ticks: USAGE:unknown" "$(printf '%s\n' "$OUT" | tail -n 1 | grep -q '^USAGE:unknown	.*pid [0-9]*.*hora'; echo $?)"
prune "v3" v6
check "16. y el borrado no toca nada (código 6)" "$([ "$RC" -eq 6 ] && [ -d $A/releases/v3 ]; echo $?)"
stop_dep
# Un cambio sin ticks (de un módulo anterior) después del arranque, luego un salto de hora de
# +10 min y un cambio con ticks: la fecha del cambio sin ticks parece anterior al arranque.
reset
ln -sfn "$A/releases/v3" "$A/current"; chown -h dep:dep "$A/current"
printf '%s\trollback\tv6\tv3\tt@ctr\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$A/.macss/history"
sleep 3
as_dep_bg "cd / && exec sh -c 'sleep 600; :' $A/current/dist/main.js"
sleep 4
ln -sfn "$A/releases/v4" "$A/current"; chown -h dep:dep "$A/current"
printf '%s\tdeploy\tv3\tv4\tt@ctr\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$A/.macss/history"
sleep 1
shift_history '-600 sec'; touch -h -d '-600 sec' "$A/current"
sw v4 v6 deploy
probe
check "16. cambio sin ticks, salto de +10 min y cambio con ticks: USAGE:unknown" "$(printf '%s\n' "$OUT" | tail -n 1 | grep -q '^USAGE:unknown	.*pid [0-9]*'; echo $?)"
prune "v3" v6
check "16. y el borrado no toca v3 (código 6)" "$([ "$RC" -eq 6 ] && [ -d $A/releases/v3 ]; echo $?)"
stop_dep
# Cambios sin ticks seguidos de uno de otro arranque: también son de antes de este arranque.
reset
printf '%s\tdeploy\tv5\tv6\tt@ctr\t00000000-0000-4000-8000-000000000000:5\n' "$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)" >> "$A/.macss/history"
touch -h -d "$(tail -n 1 $A/.macss/history | cut -f1)" "$A/current"
as_dep_bg "cd / && exec sh -c 'sleep 600; :' $A/current/dist/main.js"
sleep 1
probe
check "16. sin ticks y luego otro arranque: el proceso es del release actual" \
    "$(printf '%s\n' "$OUT" | grep -q '^INUSE:v6	pid [0-9]* (sh): ' && [ "$(printf '%s\n' "$OUT" | tail -n 1)" = 'USAGE:ok' ]; echo $?)"
stop_dep
# Salto hacia atrás: el cambio a v3 se escribió antes del salto y quedó con una fecha posterior.
reset
ln -sfn "$A/releases/v3" "$A/current"; chown -h dep:dep "$A/current"
printf '%s\trollback\tv6\tv3\tt@ctr\n' "$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)" >> "$A/.macss/history"
as_dep_bg "cd / && exec sh -c 'sleep 600; :' $A/current/dist/main.js"
sleep 4
ln -sfn "$A/releases/v6" "$A/current"; chown -h dep:dep "$A/current"
printf '%s\tdeploy\tv3\tv6\tt@ctr\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$A/.macss/history"
probe
check "16. salto hacia atrás sin ticks (fechas que retroceden): USAGE:unknown" "$(printf '%s\n' "$OUT" | tail -n 1 | grep -q '^USAGE:unknown	'; echo $?)"
stop_dep
reset
ln -sfn "$A/releases/v3" "$A/current"; chown -h dep:dep "$A/current"
printf '%s\trollback\tv6\tv3\tt@ctr\t%s\n' "$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)" "$(bash -c '. /scripts/Release-Lib.sh; macss_clock_mark')" >> "$A/.macss/history"
sleep 3
as_dep_bg "cd / && exec sh -c 'sleep 600; :' $A/current/dist/main.js"
sleep 4
sw v3 v4 deploy; sleep 3; sw v4 v6 deploy; sleep 3
probe
check "16. el mismo salto con ticks: v3" "$(inuse_v3; echo $?)"
stop_dep
# Cambios de otro arranque del sistema: anteriores a cualquier proceso vivo.
reset
OTHER=00000000-0000-4000-8000-000000000000
: > "$A/.macss/history"
for p in "- v4" "v4 v5" "v5 v6"; do
    set -- $p
    printf '%s\tdeploy\t%s\t%s\tt@ctr\t%s:%s\n' "$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "$OTHER" 99999999 >> "$A/.macss/history"
done
touch -h -d "$(tail -n 1 $A/.macss/history | cut -f1)" "$A/current"
as_dep_bg "cd / && exec sh -c 'sleep 600; :' $A/current/dist/main.js"
sleep 1
probe
check "16. cambios de otro arranque: el proceso es del release actual" \
    "$(printf '%s\n' "$OUT" | grep -q '^INUSE:v6	pid [0-9]* (sh): ' && [ "$(printf '%s\n' "$OUT" | tail -n 1)" = 'USAGE:ok' ]; echo $?)"
stop_dep

echo "==> 17. pm2 o systemctl que ignoran SIGTERM"
reset
mkdir -p /home/dep/.pm2 /home/dep/fakebin
printf '#!/bin/sh\ntrap "" TERM\nwhile :; do sleep 1; done\n' > /home/dep/fakebin/pm2
cp /home/dep/fakebin/pm2 /home/dep/fakebin/systemctl
chmod +x /home/dep/fakebin/pm2 /home/dep/fakebin/systemctl
chown -R dep:dep /home/dep
su - dep -c 'nohup bash -c "exec -a \"PM2 v5.3.0: God Daemon (/home/dep/.pm2)\" sleep 1000" >/dev/null 2>&1 & printf %s $! > ~/.pm2/pm2.pid'
sleep 1
T0=$(date +%s)
prune "v1" v6 "" "MACSS_PM2_TIMEOUT=2 PATH=/home/dep/fakebin:/usr/local/bin:/usr/bin:/bin"
T1=$(date +%s)
check "17. pm2 que ignora SIGTERM: código 6, nada borrado, en menos de 20 s" "$([ "$RC" -eq 6 ] && [ -d $A/releases/v1 ] && [ $((T1 - T0)) -lt 20 ]; echo $?)"
check "17. y no quedó ningún pm2 falso corriendo" "$(! grep -qs 'fakebin/pm2' /proc/[0-9]*/cmdline; echo $?)"
stop_dep; rm -rf /home/dep/.pm2
T0=$(date +%s)
prune "v1" v6 "" "MACSS_PM2_TIMEOUT=2 PATH=/home/dep/fakebin:/usr/local/bin:/usr/bin:/bin"
T1=$(date +%s)
check "17. systemctl que no contesta: código 6, lo nombra, en menos de 20 s" \
    "$([ "$RC" -eq 6 ] && has 'systemctl' && [ -d $A/releases/v1 ] && [ $((T1 - T0)) -lt 20 ]; echo $?)"
check "17. y suelta el bloqueo" "$(su - dep -c "flock -n $A/.macss/lock true"; echo $?)"
stop_dep; rm -rf /home/dep/fakebin

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS caso(s) fallaron."; exit 1; fi
echo "Todo en verde."
CONTAINER
