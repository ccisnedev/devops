#!/usr/bin/env bash
# Prueba de comportamiento de Test-NodeProcessRelease.sh en contenedores limpios (ADR 0027 §6): de
# cada proceso de la app, su directorio, su script y si arrancó con código en línea; y quién
# atiende el puerto del healthcheck.
#
# Lo que se comprueba son fallas operativas. La configuración de arranque del operador (opciones
# de node, módulos que se precargan) no se analiza: lo que prueba qué código responde es
# health.releaseField, en el healthcheck. Cada caso arranca procesos con cwd en el release r1 y
# mira lo que devuelve el sondeo:
#   PROC:<nombre>\t<pid>\t<release del directorio>\t<release del script>\t<arranque>\t<modo>\t<node>
#   LISTEN:<pid>\t<app|child|pm2|other>\t<comando> | LISTEN:? | LISTEN:none
#
# pm2:
#   1. el arranque del despliegue: nada que señalar; el puerto lo atiende el proceso de la app
#   2. interpreter_args --eval, node_args -p y --eval=: el arranque dice la opción
#   3. arranques legítimos (--max-old-space-size, --enable-source-maps, --inspect, -r de un
#      archivo propio): nada que señalar
#   4. un -r de otro release ya no se analiza: lo prueba health.releaseField
#   5. modo cluster con node_args: los workers, y el puerto lo atiende el daemon de pm2
#   6. un alias fuera de la app (/tmp/demo-alias -> releases/r2) con el nombre del ecosystem y un
#      señuelo bajo current: el proceso del alias aparece, con cwd y script de r2 (H5)
#   7. un proceso por ese alias que el ecosystem no nombra también aparece (H5)
#   8. un nombre que declara el ecosystem y no corre se informa
#   9. otro proceso en el puerto (fuera de pm2): other (H6)
#  10. un hijo de la app en el puerto: child
#  11. nadie en el puerto: none
# systemd (sin systemd en el contenedor: un systemctl que solo responde el MainPID):
#  12. node <script>: nada que señalar; el puerto lo atiende el MainPID
#  13. node --eval <código>: el arranque dice --eval
#  14. una opción con valor no se toma por el script, también escrita con '_' (--inspect_port)
#  15. otro proceso en el puerto: other (H6)
#  16. un hijo del MainPID en el puerto: child
#  17. el proceso que escucha no se puede leer (de root, y el sondeo como deploy): ?
# La marca de fin (los dos):
#  18. un sondeo que termina bien sale con 0 y su última línea es PROBE:end
#  19. uno que termina con otro código (exit 3, o un comando que falla con set -e) no la escribe
# systemd de verdad, como PID 1 (un segundo contenedor):
#  20. la unidad de la app: su MainPID, y el puerto lo atiende él
#  21. la unidad arranca de r1 pero un proceso suelto de r2 tiene el puerto: other (H6, C10-06)
#  22. un hijo del MainPID en el puerto: child
#
# Uso: bash TestNodeProcessReleaseStart.container.test.sh [ruta-a-Private/scripts]
#      SD_CONTAINER=<nombre> cambia el nombre del contenedor de systemd.
# Requiere: docker; el contenedor de systemd corre con --privileged.
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="node:22-bookworm-slim"
SD_CT="${SD_CONTAINER:-macss-node-probe-systemd-test}"
echo "Scripts dir: $SCRIPTS_DIR"
RC=0

# Lo común a los dos contenedores: dos releases, el sondeo y las comprobaciones.
COMMON=$(cat <<'COMMON'
useradd -m -s /bin/bash deploy
APP=/opt/app/demo
REL=$APP/releases
PORT=3990
for R in r1 r2; do
    mkdir -p "$REL/$R"
    echo 'require("http").createServer((q, s) => s.end("ok")).listen(+process.env.PORT || 3990, "127.0.0.1");' > "$REL/$R/server.js"
    echo '// precarga sin efectos' > "$REL/$R/hook.js"
    echo 'setInterval(() => {}, 1 << 30);' > "$REL/$R/worker.js"
    echo 'require("child_process").spawn(process.execPath, [__dirname + "/server.js"], { stdio: "ignore" }); setInterval(() => {}, 1 << 30);' > "$REL/$R/spawn.js"
done
ln -sfn "$REL/r1" "$APP/current"
chown -R deploy:deploy /opt/app
AS_DEPLOY=(setpriv --reuid=deploy --regid=deploy --init-groups --)

probe_script() { # $1 pm2|systemd -> /tmp/probe.sh
    sed -e "s#__APP_DIR__#$APP#g" -e "s/__NAME__/demo/g" -e "s/__PROCESS_MANAGER__/$1/g" -e "s/__PORT__/$PORT/g" \
        /scripts/Test-NodeProcessRelease.sh > /tmp/probe.sh
    chmod 644 /tmp/probe.sh
}
probe() { # $1 pm2|systemd [$2 deploy: el sondeo como deploy] -> la salida del sondeo
    probe_script "$1"
    if [ "${2:-}" = deploy ]; then "${AS_DEPLOY[@]}" env HOME=/home/deploy bash /tmp/probe.sh 2>/dev/null || true
    else bash /tmp/probe.sh 2>/dev/null || true; fi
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
NV="$(node -v)"   # la versión de Node con que corre cada proceso (el séptimo campo, ADR 0031)
check() { # $1 descripción  $2 texto  $3 regex (bash) que alguna línea tiene que cumplir
    local l
    while IFS= read -r l; do
        if [[ "$l" =~ $3 ]]; then echo "  ok: $1"; return; fi
    done <<< "$2"
    echo "  FAIL: $1"; echo "        salida: [${2//$T/<TAB>}]"; FAILS=$((FAILS + 1))
}
check_not() { # $1 descripción  $2 texto  $3 regex que ninguna línea puede cumplir
    local l
    while IFS= read -r l; do
        if [[ "$l" =~ $3 ]]; then echo "  FAIL: $1"; echo "        línea: [${l//$T/<TAB>}]"; FAILS=$((FAILS + 1)); return; fi
    done <<< "$2"
    echo "  ok: $1"
}
wait_port() { # $1 puerto: hasta que alguien escuche
    local i
    for i in $(seq 1 30); do (: < "/dev/tcp/127.0.0.1/$1") 2>/dev/null && return 0; sleep 0.2; done
    return 1
}
wait_free() { # $1 puerto: hasta que nadie escuche
    local i
    for i in $(seq 1 50); do (: < "/dev/tcp/127.0.0.1/$1") 2>/dev/null || return 0; sleep 0.2; done
    return 1
}
# Un proceso suelto de r2 en PORT, fuera del gestor de procesos; /tmp/stray.pid es el de node.
start_stray() { (cd "$REL/r2" && { PORT=$PORT nohup node server.js >/dev/null 2>&1 & echo $! > /tmp/stray.pid; }); wait_port $PORT; }
stop_stray() { kill "$(cat /tmp/stray.pid)" 2>/dev/null; wait_free $PORT; }
COMMON
)

# ── pm2 y systemd falso ──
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
check "1. el arranque del despliegue: nada que señalar" "$out" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}fork${T}${NV}\$"
check "1. el puerto lo atiende el proceso de la app" "$out" "^LISTEN:$(pm2 pid demo)${T}app${T}"
check "18a. pm2: termina con 0 y PROBE:end al final" "$(ending pm2)" '^0 PROBE:end$'
check "19a. pm2: con exit 3 al final, sin PROBE:end" "$(ending pm2 'exit 3')" '^3 '
check "19b. pm2: con un comando que falla al final (set -e), sin PROBE:end" "$(ending pm2 'set -e; false')" '^1 '

start_pm2 '{"interpreter_args":["--eval","require(\"/opt/app/demo/releases/r2/server.js\")"]}'
check "2a. interpreter_args --eval: el arranque dice --eval" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}--eval${T}"
start_pm2 '{"node_args":"-p require(\"/opt/app/demo/releases/r2/server.js\")&&0"}'
check "2b. node_args -p: el arranque dice -p" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-p${T}"
start_pm2 '{"node_args":["--eval=require(\"/opt/app/demo/releases/r2/server.js\")"]}'
check "2c. node_args --eval=: el arranque dice --eval" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}--eval${T}"

start_pm2 '{"node_args":["--max-old-space-size=128","--enable-source-maps","--inspect=127.0.0.1:0","-r","./hook.js"]}'
out="$(probe pm2)"
check "3. arranques legítimos: nada que señalar" "$out" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}fork${T}${NV}\$"
check "3. y el puerto lo atiende la app" "$out" "^LISTEN:$(pm2 pid demo)${T}app${T}"

start_pm2 '{"node_args":["-r","../r2/hook.js"]}'
check "4. un -r de otro release ya no se analiza: nada que señalar" "$(probe pm2)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}fork${T}${NV}\$"

start_pm2 '{"exec_mode":"cluster","instances":2,"node_args":"--max-old-space-size=128"}'
out="$(probe pm2)"
check "5. cluster: un worker" "$out" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}cluster${T}${NV}\$"
n="$(grep -c "^PROC:demo${T}" <<< "$out" || true)"
check "5. cluster: los dos workers" "$n" '^2$'
check "5. cluster: el puerto lo atiende el daemon de pm2" "$out" "^LISTEN:$(cat /root/.pm2/pm2.pid)${T}pm2${T}"
check_not "5. cluster: ningún otro proceso en el puerto" "$out" "^LISTEN:.*${T}(other|child)${T}"

ln -sfn "$REL/r2" /tmp/demo-alias
start_pm2 '[{"script":"/tmp/demo-alias/server.js","cwd":"/tmp/demo-alias"},{"name":"demo-worker","script":"worker.js"}]'
out="$(probe pm2)"
check "6. el proceso del alias, con su nombre, aparece desde r2 (H5)" "$out" "^PROC:demo${T}${PID}${T}r2${T}r2${T}-${T}fork${T}${NV}\$"
check "6. y el señuelo bajo current, también" "$out" "^PROC:demo-worker${T}${PID}${T}r1${T}r1${T}-${T}fork${T}${NV}\$"

start_pm2 '{}'
(cd /tmp/demo-alias && PORT=3992 pm2 start /tmp/demo-alias/server.js --name legacy --cwd /tmp/demo-alias >/dev/null 2>&1); sleep 1
check "7. un proceso por el alias que el ecosystem no nombra aparece (H5)" "$(probe pm2)" "^PROC:legacy${T}${PID}${T}r2${T}r2${T}-${T}fork${T}${NV}\$"
pm2 delete legacy >/dev/null 2>&1 || true

start_pm2 '[{},{"name":"demo-jobs","script":"worker.js"}]'
pm2 delete demo-jobs >/dev/null 2>&1; sleep 1
check "8. un nombre del ecosystem que no corre se informa" "$(probe pm2)" "^PROC:demo-jobs${T}0${T}-${T}-${T}-${T}[^${T}]*${T}-\$"

start_pm2 '{"env":{"PORT":"3993"}}'
start_stray
check "9. otro proceso en el puerto: other (H6)" "$(probe pm2)" "^LISTEN:$(cat /tmp/stray.pid)${T}other${T}node\$"
stop_stray

start_pm2 '{"script":"spawn.js"}'
wait_port $PORT
check "10. un hijo de la app en el puerto: child" "$(probe pm2)" "^LISTEN:${PID}${T}child${T}node\$"

start_pm2 '{"env":{"PORT":"3993"}}'
check "11. nadie en el puerto: none" "$(probe pm2)" '^LISTEN:none$'
pm2 delete all >/dev/null 2>&1 || true
pm2 kill >/dev/null 2>&1 || true

echo "==> systemd (systemctl falso)"
cat > /usr/local/bin/systemctl <<'SH'
#!/bin/bash
[ "$*" = "show -p MainPID --value demo" ] && cat /tmp/main.pid
SH
chmod +x /usr/local/bin/systemctl
start_unit() { # [-u] el proceso que sería el MainPID (con -u, como deploy), con cwd en r1
    local as=()
    if [ "$1" = "-u" ]; then as=("${AS_DEPLOY[@]}"); shift; fi
    [ -s /tmp/main.pid ] && kill "$(cat /tmp/main.pid)" 2>/dev/null; wait_free $PORT; sleep 0.3
    (cd "$REL/r1" && { nohup "${as[@]}" "$@" >/dev/null 2>&1 & echo $! > /tmp/main.pid; })
    sleep 1
}
start_unit node "$REL/r1/server.js"
out="$(probe systemd)"
check "12. node <script>: nada que señalar" "$out" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}-${T}${NV}\$"
check "12. el puerto lo atiende el MainPID" "$out" "^LISTEN:$(cat /tmp/main.pid)${T}app${T}node\$"
check "18b. systemd: termina con 0 y PROBE:end al final" "$(ending systemd)" '^0 PROBE:end$'
start_unit node --eval "require('$REL/r2/server.js')"
check "13. node --eval: el arranque dice --eval" "$(probe systemd)" "^PROC:demo${T}${PID}${T}r1${T}[^${T}]*${T}--eval${T}"
start_unit node --title demo-api server.js
check "14a. una opción con valor no se toma por el script" "$(probe systemd)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}-${T}${NV}\$"
start_unit node --inspect_port 9230 server.js
check "14b. también escrita con '_', como la acepta node" "$(probe systemd)" "^PROC:demo${T}${PID}${T}r1${T}r1${T}-${T}-${T}${NV}\$"

start_unit env PORT=3994 node server.js
start_stray
check "15. otro proceso en el puerto: other (H6)" "$(probe systemd)" "^LISTEN:$(cat /tmp/stray.pid)${T}other${T}node\$"
stop_stray

start_unit node spawn.js
wait_port $PORT
out="$(probe systemd)"
check "16. un hijo del MainPID en el puerto: child" "$out" "^LISTEN:${PID}${T}child${T}node\$"
check "16. y el MainPID es el de spawn.js" "$out" "^PROC:demo${T}$(cat /tmp/main.pid)${T}r1${T}r1${T}-${T}-${T}${NV}\$"

start_unit -u env PORT=3994 node server.js
start_stray
out="$(probe systemd deploy)"
check "17. el MainPID de deploy se lee..." "$out" "^PROC:demo${T}$(cat /tmp/main.pid)${T}r1${T}r1${T}-${T}-${T}${NV}\$"
check "17. ...pero el que escucha es de root y no se puede leer: ?" "$out" '^LISTEN:\?$'
stop_stray; kill "$(cat /tmp/main.pid)" 2>/dev/null || true

if [ "$FAILS" -gt 0 ]; then echo "FALLARON $FAILS CASOS"; exit 1; fi
echo "PM2-AND-FAKE-SYSTEMD-OK"
PM2
} | docker run -i --rm -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -s || RC=1

# ── systemd de verdad, como PID 1 ──
echo "==> systemd como PID 1 ($SD_CT)"
cleanup() { docker rm -f "$SD_CT" >/dev/null 2>&1 || true; }
cleanup
trap cleanup EXIT
docker run -d --name "$SD_CT" --privileged --cgroupns=private -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -c \
    'apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq systemd systemd-sysv dbus procps >/dev/null && exec /sbin/init' >/dev/null
state=''
for _ in $(seq 1 120); do
    state="$(docker exec "$SD_CT" systemctl is-system-running 2>/dev/null || true)"
    case "$state" in running|degraded) break ;; esac
    sleep 2
done
echo "  systemd: ${state:-sin respuesta}"

{
printf '%s\n' 'set -uo pipefail'
printf '%s\n' "$COMMON"
cat <<'SD'
unit() { # $1 ExecStart
    cat > /etc/systemd/system/demo.service <<EOF
[Service]
Type=simple
User=deploy
WorkingDirectory=/opt/app/demo/current
Environment=PORT=$PORT
ExecStart=$1
EOF
    systemctl daemon-reload
    systemctl restart demo
    sleep 1
}
NODE="$(command -v node)"
unit "$NODE /opt/app/demo/current/server.js"
wait_port $PORT
main="$(systemctl show -p MainPID --value demo)"
out="$(probe systemd deploy)"
check "20. la unidad: su MainPID corre desde r1" "$out" "^PROC:demo${T}${main}${T}r1${T}r1${T}-${T}-${T}${NV}\$"
check "20. y el puerto lo atiende él" "$out" "^LISTEN:${main}${T}app${T}node\$"

# C10-06: con la unidad detenida queda un proceso suelto de r2 en el puerto, y el server de r1
# sigue vivo aunque listen() falle.
systemctl stop demo
(cd "$REL/r2" && PORT=$PORT setsid "${AS_DEPLOY[@]}" nohup node server.js >/dev/null 2>&1 &); wait_port $PORT
echo 'process.on("uncaughtException", () => {}); require("./server.js"); setInterval(() => {}, 1 << 30);' > "$REL/r1/tolerant.js"
unit "$NODE /opt/app/demo/current/tolerant.js"
main="$(systemctl show -p MainPID --value demo)"
out="$(probe systemd deploy)"
check "21. la unidad corre desde r1..." "$out" "^PROC:demo${T}${main}${T}r1${T}r1${T}-${T}-${T}${NV}\$"
check "21. ...pero el puerto lo atiende otro proceso: other (H6)" "$out" "^LISTEN:${PID}${T}other${T}node\$"
pkill -u deploy -f 'node server.js' || true
systemctl stop demo; sleep 0.5

unit "$NODE /opt/app/demo/current/spawn.js"
wait_port $PORT
check "22. un hijo del MainPID en el puerto: child" "$(probe systemd deploy)" "^LISTEN:${PID}${T}child${T}node\$"
systemctl stop demo

if [ "$FAILS" -gt 0 ]; then echo "FALLARON $FAILS CASOS"; exit 1; fi
echo "REAL-SYSTEMD-OK"
SD
} | docker exec -i "$SD_CT" bash -s || RC=1
if [ "$RC" -ne 0 ]; then echo "FALLARON CASOS DEL SONDEO"; exit 1; fi
echo "ALL NODE-PROCESS-START CONTAINER TESTS PASSED"
