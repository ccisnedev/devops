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
    for r in r1 r2 r3 r4 r5 r6; do mk "$r"; done
    ln -s "$A/shared/.env" "$A/releases/r1/.env"
    ln -sfn "$A/releases/r6" "$A/current"
    {
        printf '2026-12-01T10:00:00Z\tdeploy\t-\tr1\tt@ctr\n'
        printf '2026-12-02T10:00:00Z\tdeploy\tr1\tr2\tt@ctr\n'
        printf '2026-12-03T10:00:00Z\tdeploy\tr2\tr3\tt@ctr\n'
        printf '2026-12-04T10:00:00Z\tdeploy\tr3\tr4\tt@ctr\n'
        printf '2026-12-05T10:00:00Z\tdeploy\tr4\tr5\tt@ctr\n'
        printf '2026-12-06T10:00:00Z\tdeploy\tr5\tr6\tt@ctr\n'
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

echo "==> 1. sondeo sin nada en uso"
reset
probe
check "1. USAGE:ok es la última línea" "$([ "$(printf '%s\n' "$OUT" | tail -n 1)" = 'USAGE:ok' ]; echo $?)"
check "1. ningún INUSE" "$(! has 'INUSE:'; echo $?)"
check "1. REL trae 7 columnas, la última es la del historial" \
    "$(printf '%s\n' "$OUT" | grep -q "^REL:r3	2026-12-03T10:00:00Z	history	[0-9]*	1.0.0	ok	2026-12-03T10:00:00Z$"; echo $?)"

echo "==> 2. procesos que usan releases viejos"
reset
as_dep_bg "cd $A/releases/r1 && MY_SECRET=topsecret123 exec sleep 301"
as_dep_bg "exec 3>>$A/releases/r2/app.log; cd /; exec sleep 302"
as_dep_bg "cd /; sh -c 'sleep 303; :' $A/releases/r3/bin/worker --token=topsecret456"
sleep 1
probe
check "2. el directorio de trabajo en r1" "$(has 'INUSE:r1	pid' && printf '%s\n' "$OUT" | grep -q '^INUSE:r1	pid [0-9]* (sleep): directorio de trabajo$'; echo $?)"
check "2. un archivo abierto en r2" "$(printf '%s\n' "$OUT" | grep -q '^INUSE:r2	pid [0-9]* (sleep): archivo abierto$'; echo $?)"
check "2. una ruta de la línea de comando en r3" "$(printf '%s\n' "$OUT" | grep -q '^INUSE:r3	pid [0-9]* (sh): línea de comando$'; echo $?)"
check "2. ni el entorno ni la línea de comando salen en la salida" "$(! has 'topsecret'; echo $?)"
check "2. USAGE:ok" "$([ "$(printf '%s\n' "$OUT" | tail -n 1)" = 'USAGE:ok' ]; echo $?)"

echo "==> 4. el borrado protege lo que está en uso, current, previous y el recién desplegado"
prune "r1 r2 r3 r4 r5 r6" r6 r4
check "4. código 0" "$([ "$RC" -eq 0 ]; echo $?)"
check "4. r1, r2 y r3 en uso: KEPT" "$(has 'KEPT:r1	en uso: pid' && has 'KEPT:r2	en uso: pid' && has 'KEPT:r3	en uso: pid'; echo $?)"
check "4. r4 recién desplegado, r5 previous, r6 current: KEPT" "$(has 'KEPT:r4	recién desplegado' && has 'KEPT:r5	es previous' && has 'KEPT:r6	es current'; echo $?)"
stop_dep
prune "r1 r2 r3" r6
check "4. sin los procesos, r1..r3 se borran: PRUNED con su tamaño" "$(has 'PRUNED:r1	' && has 'PRUNED:r2	' && has 'PRUNED:r3	' && [ "$RC" -eq 0 ]; echo $?)"
check "4. las carpetas ya no están y no queda ninguna .prune-*" "$([ ! -e $A/releases/r1 ] && [ ! -e $A/releases/r3 ] && [ -z "$(ls -A $A/releases | grep '^\.prune' || true)" ]; echo $?)"
check "4. r4, r5 y r6 siguen" "$([ -d $A/releases/r4 ] && [ -d $A/releases/r5 ] && [ -d $A/releases/r6 ]; echo $?)"
check "4. el historial registra cada borrado: prune, el release, '-'" \
    "$([ "$(grep -c "	prune	r[123]	-	t@ctr$" $A/.macss/history)" -eq 3 ]; echo $?)"
check "4. previous sigue siendo r5 después de las líneas prune" \
    "$([ "$(bash -c ". /scripts/Release-Lib.sh; macss_history_previous $A")" = r5 ]; echo $?)"
check "5. el symlink a shared/.env de r1 no arrastró shared/" "$([ -s $A/shared/.env ]; echo $?)"
prune "r1" r6
check "4. un release que ya no existe: GONE y código 0" "$(has 'GONE:r1' && [ "$RC" -eq 0 ]; echo $?)"

echo "==> 3. pm2"
reset
su - dep -c "cd / && pm2 ping >/dev/null && cd $A/releases/r2 && MY_SECRET=topsecret789 pm2 start /bin/sleep --name pinned -- 600 >/dev/null && pm2 stop pinned >/dev/null"
probe
check "3. un proceso de pm2 detenido con pm_cwd en r2: INUSE r2" "$(has 'INUSE:r2	pm2 pinned: pm_cwd'; echo $?)"
check "3. el entorno de pm2 no sale" "$(! has 'topsecret'; echo $?)"
su - dep -c "pm2 save >/dev/null 2>&1; pm2 kill >/dev/null 2>&1"
probe
check "3. con el daemon apagado, el dump de pm2 resurrect sigue protegiendo r2" "$(has 'INUSE:r2	pm2 pinned: pm_cwd (dump de pm2 resurrect)'; echo $?)"
check "3. y el sondeo no arrancó un daemon" "$([ ! -s /home/dep/.pm2/pm2.pid ] || ! kill -0 "$(cat /home/dep/.pm2/pm2.pid)" 2>/dev/null; echo $?)"
prune "r1 r2 r3" r6
check "3. el borrado deja r2 (pm2) y borra r1 y r3" "$(has 'KEPT:r2	en uso: pm2 pinned' && has 'PRUNED:r1' && has 'PRUNED:r3'; echo $?)"

echo "==> 8. sin node para leer la lista de pm2"
prune "r4" r6 "" "PATH=/usr/bin:/bin"
check "8. código 6 y no borró nada" "$([ "$RC" -eq 6 ] && [ -d $A/releases/r4 ] && has 'no se pudo saber'; echo $?)"
rm -rf /home/dep/.pm2

echo "==> 6. nombres raros y symlinks"
reset
mkdir -p /tmp/victim && echo keep > /tmp/victim/file && chown -R dep /tmp/victim
ln -s /tmp/victim "$A/releases/rlink"; chown -h dep:dep "$A/releases/rlink"
prune '../../tmp/victim rlink -rf r*' r6
check "6. un nombre con '..', '-rf' o un comodín: KEPT nombre no válido" "$(has 'KEPT:../../tmp/victim	nombre no válido' && has 'KEPT:-rf	nombre no válido' && has 'KEPT:r*	nombre no válido'; echo $?)"
check "6. un release que es un symlink: KEPT" "$(has 'KEPT:rlink	es un symlink'; echo $?)"
check "6. lo que apuntaba sigue ahí" "$([ -s /tmp/victim/file ] && [ -d $A/releases/r1 ]; echo $?)"

echo "==> 7. bloqueo y current cambiado"
reset
su - dep -c "flock -n $A/.macss/lock sleep 20" >/dev/null 2>&1 &
HOLDER=$!
sleep 2
prune "r1 r2" r6
stop_dep; wait "$HOLDER" 2>/dev/null
check "7. con el bloqueo tomado: código 75 y no borró nada" "$([ "$RC" -eq 75 ] && has 'otra operación' && ! has 'Permission denied' && [ -d $A/releases/r1 ] && [ -d $A/releases/r2 ]; echo $?)"
prune "r1 r2" r5
check "7. 'current' no es el que vio el sondeo: código 3 y no borró nada" "$([ "$RC" -eq 3 ] && [ -d $A/releases/r1 ]; echo $?)"
check "7. sin líneas prune en el historial" "$(! grep -q '	prune	' $A/.macss/history; echo $?)"

echo "==> 9. un release que no se puede borrar"
reset
mkdir -p "$A/releases/r2/locked" && touch "$A/releases/r2/locked/f" && chown -R root:root "$A/releases/r2/locked" && chmod 755 "$A/releases/r2/locked"
prune "r1 r2 r3" r6
check "9. código 5" "$([ "$RC" -eq 5 ]; echo $?)"
check "9. FAILED:r2 dice dónde quedó" "$(printf '%s\n' "$OUT" | grep -q "^FAILED:r2	quedó a medio borrar en $A/releases/.prune-r2-"; echo $?)"
check "9. r1 y r3 se borraron igual" "$(has 'PRUNED:r1' && has 'PRUNED:r3' && [ ! -e $A/releases/r1 ]; echo $?)"
check "9. r2 ya no aparece como release (no se puede volver a uno a medias)" "$([ ! -e $A/releases/r2 ]; echo $?)"

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS caso(s) fallaron."; exit 1; fi
echo "Todo en verde."
CONTAINER
