#!/usr/bin/env bash
# Prueba de comportamiento de Switch-Release.sh en un contenedor limpio: toda salida sin mover
# 'current' (código distinto de 0) termina con CURRENT:<estado>, lo que el servidor ve de 'current'
# en ese momento (ADR 0026 §8, ADR 0027 §7). Sin esa línea, el error de una vuelta automática que
# falla solo podía decir que 'current' "puede estar" en el destino.
#
#   1. 'current' no es un symlink (código 1): CURRENT:notlink
#   2. 'current' no existe (código 1): CURRENT:none
#   3. 'current' cambió desde el plan (código 3): CURRENT:<a lo que apunta ahora>
#   4. el destino no existe (código 4): CURRENT:<el release activo>
#   5. el destino está incompleto (código 4): CURRENT:<el release activo>
#   6. otra operación tiene el bloqueo (código 75): CURRENT:<el release activo>
#   7. un fallo de set -e (no puede crear el symlink temporal): CURRENT:<el release activo>
#   8. la carpeta de la app no se puede leer (set -e en el bloqueo): CURRENT:unreadable
#   9. el cambio que sale bien (código 0): SWITCHED: y ningún CURRENT:
#
# Uso: bash SwitchReleaseCurrent.container.test.sh [ruta-a-Private/scripts]
# Requiere: docker.
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="debian:bookworm-slim"
echo "Scripts dir: $SCRIPTS_DIR"

docker run -i --rm -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -s <<'CONTAINER'
set -uo pipefail
useradd -m dep

FAILS=0
check() { # $1 descripción  $2 condición (0 = ok)
    if [ "$2" -eq 0 ]; then echo "  ok: $1"; else echo "  FAIL: $1"; echo "        código: $RC; salida:"; printf '%s\n' "$OUT" | sed 's/^/          /'; FAILS=$((FAILS + 1)); fi
}
mk() { # $1 carpeta de la app  $2 release: completo (RELEASE y el entrypoint)
    mkdir -p "$1/releases/$2"
    printf 'release=%s\n' "$2" > "$1/releases/$2/RELEASE"
    echo '' > "$1/releases/$2/server.js"
}
# $1 destino  $2 lo que vio el plan  $3 carpeta de la app  [$4 usuario]: deja la salida en OUT y
# el código en RC. Se arma como Get-ReleaseScript: Release-Lib.sh, el chequeo y el script.
switch() {
    { cat /scripts/Release-Lib.sh; echo; cat /scripts/ReleaseCheck-NodeApi.sh; echo; cat /scripts/Switch-Release.sh; } |
        sed -e "s#__APP_DIR__#$3#g" -e "s#__TARGET__#$1#g" -e "s#__EXPECTED_CURRENT__#$2#g" \
            -e 's/__ACTION__/rollback/g' -e 's/__ACTOR__/t@ctr/g' -e 's#__ENTRYPOINT__#server.js#g' > /tmp/switch.sh
    chmod 644 /tmp/switch.sh
    if [ -n "${4:-}" ]; then OUT="$(su -s /bin/bash "$4" -c 'bash /tmp/switch.sh' 2>&1)"; else OUT="$(bash /tmp/switch.sh 2>&1)"; fi
    RC=$?
}
last() { printf '%s\n' "$OUT" | tail -n 1; }

A=/opt/app/demo
reset() { rm -rf "$A"; mk "$A" r1; mk "$A" r2; ln -sfn "$A/releases/r2" "$A/current"; }

echo "==> códigos 1 y 3"
reset; rm "$A/current"; mkdir "$A/current"
switch r1 r2 "$A"
check "1. 'current' no es un symlink: código 1 y CURRENT:notlink" "$([ "$RC" -eq 1 ] && [ "$(last)" = 'CURRENT:notlink' ]; echo $?)"

reset; rm "$A/current"
switch r1 r2 "$A"
check "2. 'current' no existe: código 1 y CURRENT:none" "$([ "$RC" -eq 1 ] && [ "$(last)" = 'CURRENT:none' ]; echo $?)"

reset; mk "$A" r0; ln -sfn "$A/releases/r0" "$A/current"
switch r1 r2 "$A"
check "3. 'current' cambió desde el plan: código 3 y CURRENT:r0" "$([ "$RC" -eq 3 ] && [ "$(last)" = 'CURRENT:r0' ]; echo $?)"

echo "==> código 4"
reset
switch r9 r2 "$A"
check "4. el destino no existe: código 4 y CURRENT:r2" "$([ "$RC" -eq 4 ] && [ "$(last)" = 'CURRENT:r2' ]; echo $?)"

reset; rm "$A/releases/r1/RELEASE"
switch r1 r2 "$A"
check "5. el destino está incompleto: código 4 y CURRENT:r2" "$([ "$RC" -eq 4 ] && [ "$(last)" = 'CURRENT:r2' ]; echo $?)"

echo "==> código 75"
reset; mkdir -p "$A/.macss"
( flock -n 9 && sleep 20 ) 9>"$A/.macss/lock" &
HOLDER=$!
sleep 1
switch r1 r2 "$A"
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
check "6. con el bloqueo tomado: código 75 y CURRENT:r2" "$([ "$RC" -eq 75 ] && [ "$(last)" = 'CURRENT:r2' ]; echo $?)"
check "6. 'current' sigue en r2" "$([ "$(readlink "$A/current")" = "$A/releases/r2" ]; echo $?)"

echo "==> set -e"
# La carpeta de la app es de root; el bloqueo, del usuario: el symlink temporal no se puede crear.
reset; mkdir -p "$A/.macss"; chown dep "$A/.macss"
switch r1 r2 "$A" dep
check "7. el symlink temporal no se puede crear: código distinto de 0 y CURRENT:r2" "$([ "$RC" -ne 0 ] && [ "$(last)" = 'CURRENT:r2' ]; echo $?)"

S=/opt/app/secret
rm -rf "$S"; mk "$S" r1; mk "$S" r2; ln -sfn "$S/releases/r2" "$S/current"; chmod 700 "$S"
switch r1 r2 "$S" dep
check "8. la carpeta de la app no se puede leer: código distinto de 0 y CURRENT:unreadable" "$([ "$RC" -ne 0 ] && [ "$(last)" = 'CURRENT:unreadable' ]; echo $?)"

echo "==> código 0"
reset
switch r1 r2 "$A"
check "9. el cambio sale bien: código 0, SWITCHED:r2>r1 y ningún CURRENT:" \
    "$([ "$RC" -eq 0 ] && [ "$(last)" = 'SWITCHED:r2>r1' ] && ! printf '%s\n' "$OUT" | grep -q '^CURRENT:'; echo $?)"

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS caso(s) fallaron."; exit 1; fi
echo "Todo en verde."
CONTAINER
