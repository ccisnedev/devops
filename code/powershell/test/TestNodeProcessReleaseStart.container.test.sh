#!/usr/bin/env bash
# Prueba de comportamiento de Test-NodeProcessRelease.sh en un contenedor limpio: lo que lee del
# arranque de cada proceso, además de su directorio y su script (ADR 0027 §6).
#
# El directorio y el script no bastan: con '--eval' (o '--print', o un módulo 'data:') el código
# que corre no sale de ningún archivo, y un '--require' o un argumento puede cargar un archivo de
# otro release. Cada caso arranca un proceso con cwd en el release r1 y mira la línea que
# devuelve el sondeo:
#   PROC:<nombre>\t<pid>\t<release del directorio>\t<release del script>\t<arranque>[\t<ruta>...]
#
# pm2 (las opciones salen de pm2_env, NODE_OPTIONS del entorno del proceso):
#   1. el arranque del despliegue: nada que señalar, sin rutas
#   2. interpreter_args --eval / -p con código: el arranque dice la opción
#   3. node_args -r con una ruta de r2 absoluta, relativa (../r2) y como --require=: la ruta
#   4. --import=data:...: el arranque dice '--import data:'
#   5. un argumento del script (suelto y como clave=valor) que apunta a r2: la ruta
#   6. NODE_OPTIONS con --require de r2, también entre comillas: la ruta
#   7. -r de un archivo del propio release: nada que señalar
# systemd (sin systemd en el contenedor: un systemctl que solo responde el MainPID):
#   8. node <script>: nada que señalar
#   9. node --eval <código>: el arranque dice --eval (antes se leía '--eval' como el script)
#  10. node -r <archivo de r2> <script>: el script es el de r1 y la ruta es la de r2
#  11. node --title <valor> <script>: una opción con valor no se toma por el script
#  12. NODE_OPTIONS=--import=data:...: el arranque dice '--import data:'
# La marca de fin (los dos):
#  13. un sondeo que termina bien sale con 0 y su última línea es PROBE:end
#  14. uno que termina con otro código (exit 3, o un comando que falla al final) no la escribe
#
# Uso: bash TestNodeProcessReleaseStart.container.test.sh [ruta-a-Private/scripts]
# Requiere: docker.
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="node:22-bookworm-slim"
echo "Scripts dir: $SCRIPTS_DIR"

docker run -i --rm -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -s <<'CONTAINER'
set -uo pipefail
apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq procps >/dev/null
npm install -g pm2 >/dev/null 2>&1

APP=/opt/app/demo
REL=$APP/releases
for R in r1 r2; do
    mkdir -p "$REL/$R"
    echo 'require("http").createServer((q, s) => s.end("ok")).listen(3990, "127.0.0.1");' > "$REL/$R/server.js"
    echo '// precarga sin efectos' > "$REL/$R/hook.js"
    echo '{}' > "$REL/$R/config.json"
done
ln -sfn "$REL/r1" "$APP/current"

probe_script() { # $1 pm2|systemd -> /tmp/probe.sh
    sed -e "s#__APP_DIR__#$APP#g" -e "s/__NAME__/demo/g" -e "s/__PROCESS_MANAGER__/$1/g" \
        /scripts/Test-NodeProcessRelease.sh > /tmp/probe.sh
}
probe() { # $1 pm2|systemd -> la línea PROC: de demo
    probe_script "$1"
    bash /tmp/probe.sh | grep '^PROC:demo' || true
}
ending() { # $1 pm2|systemd [$2 línea al final del sondeo] -> "<código> <última línea>"
    local out rc
    probe_script "$1"
    if [ -n "${2:-}" ]; then echo "$2" >> /tmp/probe.sh; fi
    out="$(bash /tmp/probe.sh 2>/dev/null)"; rc=$?
    echo "$rc ${out##*$'\n'}"
}
FAILS=0
T=$'\t'
check() { # $1 descripción  $2 línea  $3 regex (bash) que tiene que cumplir
    if [[ "$2" =~ $3 ]]; then echo "  ok: $1"; else echo "  FAIL: $1"; echo "        línea: [${2//$T/<TAB>}]"; FAILS=$((FAILS + 1)); fi
}

# ── pm2 ──
start_pm2() { # $1 campos extra del app en JSON
    pm2 delete all >/dev/null 2>&1 || true
    node -e '
        const fs = require("fs");
        const app = Object.assign({ name: "demo", script: "server.js", cwd: "/opt/app/demo/current" }, JSON.parse(process.argv[1]));
        fs.writeFileSync("/opt/app/demo/releases/r1/ecosystem.config.json", JSON.stringify({ apps: [app] }));' "$1"
    (cd "$APP/current" && pm2 start ecosystem.config.json >/dev/null 2>&1)
    sleep 2
}
PID='[1-9][0-9]*'

echo "==> pm2"
start_pm2 '{}'
check "1. el arranque del despliegue: nada que señalar" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-\$"
check "13a. pm2: termina con 0 y PROBE:end al final" "$(ending pm2)" '^0 PROBE:end$'
check "14a. pm2: con exit 3 al final, sin PROBE:end" "$(ending pm2 'exit 3')" '^3 PROC:demo'
check "14b. pm2: con un comando que falla al final, sin PROBE:end" "$(ending pm2 'false')" '^1 PROC:demo'

start_pm2 '{"interpreter_args":["--eval","require(\"/opt/app/demo/releases/r2/server.js\")"]}'
check "2a. interpreter_args --eval: el arranque dice --eval" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}--eval(${T}|\$)"
start_pm2 '{"node_args":"-p require(\"/opt/app/demo/releases/r2/server.js\")&&0"}'
check "2b. node_args -p: el arranque dice -p" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-p(${T}|\$)"

start_pm2 '{"node_args":["-r","/opt/app/demo/releases/r2/hook.js"]}'
check "3a. -r con una ruta absoluta de r2" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}r2/hook\.js\$"
start_pm2 '{"node_args":["-r","../r2/hook.js"]}'
check "3b. -r con una ruta relativa al directorio que sale a r2" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}r2/hook\.js\$"
start_pm2 '{"node_args":["--require=../r2/hook.js"]}'
check "3c. --require=<ruta de r2>" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}r2/hook\.js\$"

start_pm2 '{"node_args":["--import=data:text/javascript,0"]}'
check "4. --import=data: no es un archivo" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}--import data:(${T}|\$)"

start_pm2 '{"args":["--config","/opt/app/demo/releases/r2/config.json"]}'
check "5a. un argumento del script que apunta a r2" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}r2/config\.json\$"
start_pm2 '{"args":["config=../r2/config.json"]}'
check "5b. clave=valor con una ruta de r2" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}r2/config\.json\$"

start_pm2 '{"env":{"NODE_OPTIONS":"--require /opt/app/demo/releases/r2/hook.js"}}'
check "6a. NODE_OPTIONS con --require de r2" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}r2/hook\.js\$"
start_pm2 '{"env":{"NODE_OPTIONS":"\"--require\" \"../r2/hook.js\""}}'
check "6b. NODE_OPTIONS entre comillas" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}r2/hook\.js\$"

start_pm2 '{"node_args":["-r","./hook.js"]}'
check "7. -r de un archivo del propio release: nada que señalar" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-\$"
pm2 delete all >/dev/null 2>&1 || true
pm2 kill >/dev/null 2>&1 || true

# ── systemd ──
echo "==> systemd"
cat > /usr/local/bin/systemctl <<'SH'
#!/bin/bash
[ "$*" = "show -p MainPID --value demo" ] && cat /tmp/main.pid
SH
chmod +x /usr/local/bin/systemctl
start_unit() { # el proceso que sería el MainPID, con cwd en r1; argumentos: los de node
    [ -s /tmp/main.pid ] && kill "$(cat /tmp/main.pid)" 2>/dev/null; sleep 0.5
    (cd "$REL/r1" && { nohup "$@" >/dev/null 2>&1 & echo $! > /tmp/main.pid; })
    sleep 1
}
start_unit node "$REL/r1/server.js"
check "8. node <script>: nada que señalar" "$(probe systemd)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-\$"
check "13b. systemd: termina con 0 y PROBE:end al final" "$(ending systemd)" '^0 PROBE:end$'
start_unit node --eval "require('$REL/r2/server.js')"
check "9. node --eval: el arranque dice --eval" "$(probe systemd)" "^PROC:demo${T}${PID}${T}r1${T}[^${T}]*${T}--eval(${T}|\$)"
start_unit node -r "$REL/r2/hook.js" "$REL/r1/server.js"
check "10. node -r <r2> <script>: el script es de r1 y la ruta, de r2" "$(probe systemd)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}r2/hook\.js\$"
start_unit node --title demo-api server.js
check "11. una opción con valor no se toma por el script" "$(probe systemd)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-\$"
start_unit env NODE_OPTIONS=--import=data:text/javascript,0 node server.js
check "12. NODE_OPTIONS=--import=data:" "$(probe systemd)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}--import data:(${T}|\$)"
kill "$(cat /tmp/main.pid)" 2>/dev/null || true

if [ "$FAILS" -gt 0 ]; then echo "FALLARON $FAILS CASOS"; exit 1; fi
CONTAINER
echo "ALL NODE-PROCESS-START CONTAINER TESTS PASSED"
