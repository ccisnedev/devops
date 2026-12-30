#!/usr/bin/env bash
# Prueba de comportamiento de Install-NodeApi.sh (pm2, sin ecosystem) en un contenedor Linux.
#
# Issue #151: un shared/.env no pasa por la revision local de -Apply (vive en el servidor). Si
# bash no lo carga como asignaciones, Install-NodeApi.sh se detiene ANTES de mover 'current'
# (exit 9): la app sigue en el release que corre, con el mismo proceso.
#
# Lo que se verifica:
#   1. un release con un .env valido se instala y arranca;
#   2. con un shared/.env que bash no carga, la instalacion sale con 9, 'current' no se mueve,
#      el proceso sigue online con el mismo pid, y el mensaje dice linea y clave, nunca el valor;
#   3. la revision no aplica con un ecosystem en el release, con systemd, ni sin reemplazar
#      __PROCESS_MANAGER__ (ahi bash no carga el .env, o no se sabe si lo hara).
#
# Usage: bash InstallNodeApiEnvGuard.container.test.sh [path-to-Private/scripts]
# Requires: docker. TEST_CONTAINER_NAME fija el nombre del contenedor (opcional).
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="node:22-bookworm-slim"
NAME="${TEST_CONTAINER_NAME:-install-envguard-$$}"
echo "Scripts dir: $SCRIPTS_DIR"

docker run --rm --name "$NAME" -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -euo pipefail -c '
  npm install -g pm2 >/dev/null 2>&1

  APP=/opt/app/demo
  PORT=3998
  mkdir -p "$APP"

  # pack R [ecosystem]: el tarball que Publish-NodeApi sube a /tmp
  pack() {
    rm -rf /tmp/pkg && mkdir -p /tmp/pkg
    cat > /tmp/pkg/server.js <<JS
require("http").createServer((_, res) => res.end("$1:" + (process.env.GREETING || "<unset>"))).listen(process.env.PORT, "127.0.0.1");
JS
    if [ "${2:-}" = eco ]; then echo "{\"apps\":[]}" > /tmp/pkg/ecosystem.config.json; fi
    tar -czf "/tmp/demo-$1.tar.gz" -C /tmp/pkg .
  }
  # install R PM SHARED: corre Install-NodeApi.sh como lo arma Get-ReleaseScript; PM "keep" no
  # reemplaza __PROCESS_MANAGER__
  install() {
    local pm_sed="-e s/__PROCESS_MANAGER__/$2/g"
    [ "$2" = keep ] && pm_sed="-e s/__NO_OP__//"
    sed -e "s/__NAME__/demo/g" -e "s/__VERSION__/1.0.0/g" -e "s#__REMOTE_ROOT__#/opt/app#g" \
        -e "s/__NODE_VERSION__/>=18/g" -e "s/__USER__/root/g" -e "s/__USE_SUDO__/0/g" \
        -e "s#__ENTRYPOINT__#server.js#g" -e "s/__RELEASE_ID__/$1/g" -e "s#__SHARED_PATHS__#$3#g" \
        $pm_sed /scripts/Install-NodeApi.sh | cat /scripts/Release-Lib.sh - > "/tmp/install-$1.sh"
    bash "/tmp/install-$1.sh"
  }

  sed -e "s/__NAME__/demo/g" -e "s/__PROCESS_MANAGER__/pm2/g" \
      -e "s#__ENTRY_PATH__#$APP/current/server.js#g" -e "s#__WORKING_DIR__#$APP/current#g" \
      -e "s#__ENV_FILE__#$APP/current/.env#g" -e "s/__PORT__/$PORT/g" -e "s/__USER__/root/g" \
      /scripts/Manage-NodeProcess.sh > /tmp/manage.sh

  fetch() { node -e "require(\"http\").get(\"http://127.0.0.1:$PORT/\", r => { let b = \"\"; r.on(\"data\", d => b += d).on(\"end\", () => console.log(b)); }).on(\"error\", () => console.log(\"<down>\"))"; }
  pid_of() { pm2 jlist | node -e "let s=\"\";process.stdin.on(\"data\",d=>s+=d).on(\"end\",()=>{const a=JSON.parse(s.slice(s.indexOf(\"[\"))).find(p=>p.name===\"demo\");console.log(a?a.pid+\":\"+a.pm2_env.status:\"none\")})"; }
  fail() { echo "FAIL: $*" >&2; exit 1; }

  # ── 1. release con un .env valido: se instala y arranca ──
  pack r1
  printf "%s\n" "PORT=$PORT" "GREETING='"'"'hello world'"'"'" > /tmp/demo.env.production
  install r1 pm2 "" >/tmp/out1 2>&1 || { cat /tmp/out1; fail "r1: la instalacion fallo"; }
  bash /tmp/manage.sh >/tmp/out1m 2>&1 || { cat /tmp/out1m; fail "r1: Manage-NodeProcess.sh fallo"; }
  sleep 1
  BODY="$(fetch)"
  [ "$BODY" = "r1:hello world" ] || fail "r1: la app respondio [$BODY]"
  BEFORE="$(pid_of)"
  case "$BEFORE" in *:online) ;; *) fail "r1: el proceso no quedo online: $BEFORE";; esac
  echo "  r1 instalado y online (pid ${BEFORE%%:*}): PASS"

  # ── 2. shared/.env que bash no carga: exit 9 antes de mover current ──
  mkdir -p "$APP/shared"
  printf "%s\n" "PORT=$PORT" "GREETING=hello s3cr3tvalue" > "$APP/shared/.env"
  pack r2
  set +e
  OUT="$(install r2 pm2 .env 2>&1)"
  RC=$?
  set -e
  echo "---- salida (r2, rc=$RC) ----"; echo "$OUT" | tail -5
  [ "$RC" -eq 9 ] || fail "r2: se esperaba exit 9, salio $RC"
  echo "$OUT" | grep -q "línea 2 (GREETING)" || fail "r2: el mensaje no dice la linea y la clave"
  if echo "$OUT" | grep -q "s3cr3tvalue"; then fail "r2: la salida muestra el valor"; fi
  if echo "$OUT" | grep -q "DEPLOYED:"; then fail "r2: la instalacion llego a desplegar"; fi
  [ "$(readlink "$APP/current")" = "$APP/releases/r1" ] || fail "r2: current se movio a $(readlink "$APP/current")"
  [ "$(pid_of)" = "$BEFORE" ] || fail "r2: el proceso cambio: antes [$BEFORE], despues [$(pid_of)]"
  BODY="$(fetch)"
  [ "$BODY" = "r1:hello world" ] || fail "r2: la app dejo de responder como antes: [$BODY]"
  echo "  r2: exit 9, current sigue en r1, el proceso sigue online (pid ${BEFORE%%:*}), sin mostrar el valor: PASS"

  # ── 3. donde bash no carga el .env, no se revisa ──
  for CASE in "r3 pm2 eco" "r4 systemd none" "r5 keep none"; do
    set -- $CASE
    pack "$1" "$3"
    install "$1" "$2" .env >/tmp/out-$1 2>&1 || { cat /tmp/out-$1; fail "$1 ($2, $3): la instalacion fallo"; }
    [ "$(readlink "$APP/current")" = "$APP/releases/$1" ] || fail "$1: current no se movio"
    echo "  $1 ($2, ecosystem: $3): no se revisa, se instala: PASS"
  done

  echo "ALL PASS"
'
