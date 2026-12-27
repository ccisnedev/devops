#!/usr/bin/env bash
# Prueba de comportamiento de Test-NodeProcessRelease.sh en contenedores limpios (ADR 0027 §6): de
# cada proceso de la app, su directorio, su script y si arrancó con código en línea.
#
# Lo que se comprueba son fallas operativas. La configuración de arranque del operador (opciones
# de node, módulos que se precargan) no se analiza: lo que prueba qué código responde es
# health.releaseField, en el healthcheck. Cada caso arranca procesos con cwd en el release r1 y
# mira lo que devuelve el sondeo:
#   PROC:<nombre>\t<pid>\t<release del directorio>\t<release del script>\t<arranque>
#
# pm2:
#   1. el arranque del despliegue: nada que señalar
#   2. interpreter_args --eval, node_args -p y --eval=: el arranque dice la opción
#   3. arranques legítimos (--max-old-space-size, --enable-source-maps, --inspect, -r de un
#      archivo propio): nada que señalar
#   4. un -r de otro release ya no se analiza: lo prueba health.releaseField
#   5. modo cluster con node_args: los workers
#   6. un alias fuera de la app (/tmp/demo-alias -> releases/r2) con el nombre del ecosystem y un
#      señuelo bajo current: el proceso del alias aparece, con cwd y script de r2 (H5)
#   7. un proceso por ese alias que el ecosystem no nombra también aparece (H5)
#   8. un nombre que declara el ecosystem y no corre se informa
# systemd (sin systemd en el contenedor: un systemctl que solo responde el MainPID):
#  12. node <script>: nada que señalar
#  13. node --eval <código>: el arranque dice --eval
#  14. una opción con valor no se toma por el script, también escrita con '_' (--inspect_port)
# La marca de fin (los dos):
#  18. un sondeo que termina bien sale con 0 y su última línea es PROBE:end
#  19. uno que termina con otro código (exit 3, o un comando que falla con set -e) no la escribe
#
# Uso: bash TestNodeProcessReleaseStart.container.test.sh [ruta-a-Private/scripts]
# Requiere: docker.
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="node:22-bookworm-slim"
echo "Scripts dir: $SCRIPTS_DIR"
RC=0

# Dos releases, el sondeo y las comprobaciones.
COMMON=$(cat <<'COMMON'
APP=/opt/app/demo
REL=$APP/releases
PORT=3990
for R in r1 r2; do
    mkdir -p "$REL/$R"
    echo 'require("http").createServer((q, s) => s.end("ok")).listen(+process.env.PORT || 3990, "127.0.0.1");' > "$REL/$R/server.js"
    echo '// precarga sin efectos' > "$REL/$R/hook.js"
    echo 'setInterval(() => {}, 1 << 30);' > "$REL/$R/worker.js"
done
ln -sfn "$REL/r1" "$APP/current"

probe_script() { # $1 pm2|systemd -> /tmp/probe.sh
    sed -e "s#__APP_DIR__#$APP#g" -e "s/__NAME__/demo/g" -e "s/__PROCESS_MANAGER__/$1/g" \
        /scripts/Test-NodeProcessRelease.sh > /tmp/probe.sh
}
probe() { # $1 pm2|systemd -> la salida del sondeo
    probe_script "$1"
    bash /tmp/probe.sh 2>/dev/null || true
}
ending() { # $1 pm2|systemd [$2 línea antes del 'exit 0' final del sondeo] -> "<código> <última línea>"
    local out rc
    probe_script "$1"
    if [ -n "${2:-}" ]; then sed -i "\$i $2" /tmp/probe.sh; fi
    out="$(bash /tmp/probe.sh 2>/dev/null)"; rc=$?
    echo "$rc ${out##*$'\n'}"
}
FAILS=0
T=$'\t'
PID='[1-9][0-9]*'
check() { # $1 descripción  $2 texto  $3 regex (bash) que alguna línea tiene que cumplir
    local l
    while IFS= read -r l; do
        if [[ "$l" =~ $3 ]]; then echo "  ok: $1"; return; fi
    done <<< "$2"
    echo "  FAIL: $1"; echo "        salida: [${2//$T/<TAB>}]"; FAILS=$((FAILS + 1))
}
wait_free() { # $1 puerto: hasta que nadie escuche
    local i
    for i in $(seq 1 50); do (: < "/dev/tcp/127.0.0.1/$1") 2>/dev/null || return 0; sleep 0.2; done
    return 1
}
COMMON
)

# ── pm2 y systemd (falso) ──
{
cat <<'SETUP'
set -uo pipefail
apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq procps >/dev/null
npm install -g pm2 >/dev/null 2>&1
SETUP
printf '%s\n' "$COMMON"
cat <<'PM2'
start_pm2() { # $1 apps del ecosystem de r1, en JSON (un objeto o una lista)
    pm2 delete all >/dev/null 2>&1 || true
    wait_free $PORT
    node -e '
        const fs = require("fs");
        const base = { name: "demo", script: "server.js", cwd: "/opt/app/demo/current" };
        const apps = [].concat(JSON.parse(process.argv[1])).map(a => Object.assign({}, base, a));
        fs.writeFileSync("/opt/app/demo/releases/r1/ecosystem.config.json", JSON.stringify({ apps }));' "$1"
    (cd "$APP/current" && pm2 start ecosystem.config.json >/dev/null 2>&1)
    sleep 2
}

echo "==> pm2"
start_pm2 '{}'
out="$(probe pm2)"
check "1. el arranque del despliegue: nada que señalar" "$out" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-\$"
check "18a. pm2: termina con 0 y PROBE:end al final" "$(ending pm2)" '^0 PROBE:end$'
check "19a. pm2: con exit 3 al final, sin PROBE:end" "$(ending pm2 'exit 3')" '^3 '
check "19b. pm2: con un comando que falla al final (set -e), sin PROBE:end" "$(ending pm2 'set -e; false')" '^1 '

start_pm2 '{"interpreter_args":["--eval","require(\"/opt/app/demo/releases/r2/server.js\")"]}'
check "2a. interpreter_args --eval: el arranque dice --eval" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}--eval\$"
start_pm2 '{"node_args":"-p require(\"/opt/app/demo/releases/r2/server.js\")&&0"}'
check "2b. node_args -p: el arranque dice -p" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-p\$"
start_pm2 '{"node_args":["--eval=require(\"/opt/app/demo/releases/r2/server.js\")"]}'
check "2c. node_args --eval=: el arranque dice --eval" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}--eval\$"

start_pm2 '{"node_args":["--max-old-space-size=128","--enable-source-maps","--inspect=127.0.0.1:0","-r","./hook.js"]}'
out="$(probe pm2)"
check "3. arranques legítimos: nada que señalar" "$out" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-\$"

start_pm2 '{"node_args":["-r","../r2/hook.js"]}'
check "4. un -r de otro release ya no se analiza: nada que señalar" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-\$"

start_pm2 '{"exec_mode":"cluster","instances":2,"node_args":"--max-old-space-size=128"}'
out="$(probe pm2)"
check "5. cluster: un worker" "$out" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-\$"
n="$(grep -c "^PROC:demo${T}" <<< "$out" || true)"
check "5. cluster: los dos workers" "$n" '^2$'

ln -sfn "$REL/r2" /tmp/demo-alias
start_pm2 '[{"script":"/tmp/demo-alias/server.js","cwd":"/tmp/demo-alias"},{"name":"demo-worker","script":"worker.js"}]'
out="$(probe pm2)"
check "6. el proceso del alias, con su nombre, aparece desde r2 (H5)" "$out" "^PROC:demo${T}${PID}${T}r2${T}r2${T}-\$"
check "6. y el señuelo bajo current, también" "$out" "^PROC:demo-worker${T}${PID}${T}r1${T}r1${T}-\$"

start_pm2 '{}'
(cd /tmp/demo-alias && PORT=3992 pm2 start /tmp/demo-alias/server.js --name legacy --cwd /tmp/demo-alias >/dev/null 2>&1); sleep 1
check "7. un proceso por el alias que el ecosystem no nombra aparece (H5)" "$(probe pm2)" "^PROC:legacy${T}${PID}${T}r2${T}r2${T}-\$"
pm2 delete legacy >/dev/null 2>&1 || true

start_pm2 '[{},{"name":"demo-jobs","script":"worker.js"}]'
pm2 delete demo-jobs >/dev/null 2>&1; sleep 1
check "8. un nombre del ecosystem que no corre se informa" "$(probe pm2)" "^PROC:demo-jobs${T}0${T}-${T}-${T}-\$"

pm2 delete all >/dev/null 2>&1 || true
pm2 kill >/dev/null 2>&1 || true

echo "==> systemd (systemctl falso)"
cat > /usr/local/bin/systemctl <<'SH'
#!/bin/bash
[ "$*" = "show -p MainPID --value demo" ] && cat /tmp/main.pid
SH
chmod +x /usr/local/bin/systemctl
start_unit() { # el proceso que sería el MainPID, con cwd en r1; argumentos: los de node
    [ -s /tmp/main.pid ] && kill "$(cat /tmp/main.pid)" 2>/dev/null; wait_free $PORT; sleep 0.3
    (cd "$REL/r1" && { nohup "$@" >/dev/null 2>&1 & echo $! > /tmp/main.pid; })
    sleep 1
}
start_unit node "$REL/r1/server.js"
out="$(probe systemd)"
check "12. node <script>: nada que señalar" "$out" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-\$"
check "18b. systemd: termina con 0 y PROBE:end al final" "$(ending systemd)" '^0 PROBE:end$'
start_unit node --eval "require('$REL/r2/server.js')"
check "13. node --eval: el arranque dice --eval" "$(probe systemd)" "^PROC:demo${T}${PID}${T}r1${T}[^${T}]*${T}--eval\$"
start_unit node --title demo-api server.js
check "14a. una opción con valor no se toma por el script" "$(probe systemd)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-\$"
start_unit node --inspect_port 9230 server.js
check "14b. también escrita con '_', como la acepta node" "$(probe systemd)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-\$"
kill "$(cat /tmp/main.pid)" 2>/dev/null || true

if [ "$FAILS" -gt 0 ]; then echo "FALLARON $FAILS CASOS"; exit 1; fi
echo "PM2-AND-FAKE-SYSTEMD-OK"
PM2
} | docker run -i --rm -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -s || RC=1

if [ "$RC" -ne 0 ]; then echo "FALLARON CASOS DEL SONDEO"; exit 1; fi
echo "ALL NODE-PROCESS-START CONTAINER TESTS PASSED"
