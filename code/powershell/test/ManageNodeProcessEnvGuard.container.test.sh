#!/usr/bin/env bash
# Prueba de comportamiento de Manage-NodeProcess.sh (pm2, camino directo) en un contenedor Linux.
#
# Regresion (issue #151): sin ecosystem, el script ejecutaba 'pm2 delete' y recien despues
# 'set -a; . .env'. Con 'set -e', una linea que bash no carga como asignacion
#
#   GREETING=hello s3cr3tvalue      (bash: GREETING=hello y el comando 's3cr3tvalue', 127)
#
# terminaba el script con la app ya borrada de pm2: servicio caido hasta corregirlo a mano.
#
# Lo que se verifica:
#   1. con el valor entre comillas simples, la app arranca y recibe el valor sin las comillas;
#   2. con el valor sin comillas, el script falla ANTES de tocar el proceso: sigue en linea, con
#      el mismo pid y la configuracion anterior; el mensaje dice linea y clave, nunca el valor;
#   3. lo mismo con una comilla sin cerrar (error de sintaxis al cargar).
#
# Usage: bash ManageNodeProcessEnvGuard.container.test.sh [path-to-Private/scripts]
# Requires: docker. TEST_CONTAINER_NAME fija el nombre del contenedor (opcional).
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="node:22-bookworm-slim"
NAME="${TEST_CONTAINER_NAME:-manage-envguard-$$}"
echo "Scripts dir: $SCRIPTS_DIR"

docker run --rm --name "$NAME" -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -euo pipefail -c '
  npm install -g pm2 >/dev/null 2>&1

  APP=/opt/app/demo
  PORT=3999
  for R in r1 r2 r3; do
    mkdir -p "$APP/releases/$R"
    cat > "$APP/releases/$R/server.js" <<EOF
require("http").createServer((_, res) => res.end("$R:" + (process.env.GREETING || "<unset>"))).listen(process.env.PORT, "127.0.0.1");
EOF
  done
  printf "%s\n" "PORT=$PORT" "GREETING='"'"'hello world'"'"'" > "$APP/releases/r1/.env"
  printf "%s\n" "PORT=$PORT" "GREETING=hello s3cr3tvalue"      > "$APP/releases/r2/.env"
  printf "%s\n" "PORT=$PORT" "GREETING='"'"'s3cr3tvalue"      > "$APP/releases/r3/.env"

  sed -e "s/__NAME__/demo/g" -e "s/__PROCESS_MANAGER__/pm2/g" \
      -e "s#__ENTRY_PATH__#$APP/current/server.js#g" -e "s#__WORKING_DIR__#$APP/current#g" \
      -e "s#__ENV_FILE__#$APP/current/.env#g" -e "s/__PORT__/$PORT/g" -e "s/__USER__/root/g" \
      /scripts/Manage-NodeProcess.sh > /tmp/manage.sh

  fetch() { node -e "require(\"http\").get(\"http://127.0.0.1:$PORT/\", r => { let b = \"\"; r.on(\"data\", d => b += d).on(\"end\", () => console.log(b)); }).on(\"error\", () => console.log(\"<down>\"))"; }
  pid_of() { pm2 jlist | node -e "let s=\"\";process.stdin.on(\"data\",d=>s+=d).on(\"end\",()=>{const a=JSON.parse(s.slice(s.indexOf(\"[\"))).find(p=>p.name===\"demo\");console.log(a?a.pid+\":\"+a.pm2_env.status:\"none\")})"; }
  fail() { echo "FAIL: $*" >&2; exit 1; }

  # ── 1. valor entre comillas simples: arranca y la app recibe el valor sin comillas ──
  ln -sfn "$APP/releases/r1" "$APP/current"
  bash /tmp/manage.sh >/tmp/out1 2>&1 || { cat /tmp/out1; fail "el despliegue con el valor entre comillas fallo"; }
  sleep 1
  BODY="$(fetch)"
  [ "$BODY" = "r1:hello world" ] || fail "la app respondio [$BODY], se esperaba [r1:hello world]"
  BEFORE="$(pid_of)"
  case "$BEFORE" in *:online) ;; *) fail "el proceso no quedo online: $BEFORE";; esac
  echo "  valor entre comillas simples: la app recibe [hello world] sin las comillas: PASS"

  # ── 2 y 3. env que bash no carga: falla antes de tocar el proceso ──
  for R in r2 r3; do
    ln -sfn "$APP/releases/$R" "$APP/current"   # como Install-NodeApi.sh antes de este script
    set +e
    OUT="$(bash /tmp/manage.sh 2>&1)"
    RC=$?
    set -e
    echo "---- salida ($R, rc=$RC) ----"; echo "$OUT" | tail -6

    [ "$RC" -ne 0 ] || fail "$R: el script salio 0 con un .env que bash no carga"
    echo "$OUT" | grep -q "linea 2 (GREETING)" || fail "$R: el mensaje no dice la linea y la clave"
    if echo "$OUT" | grep -q "s3cr3tvalue"; then fail "$R: la salida muestra el valor"; fi
    if echo "$OUT" | grep -q "Removing existing PM2 process"; then fail "$R: el script llego a borrar el proceso"; fi

    AFTER="$(pid_of)"
    [ "$AFTER" = "$BEFORE" ] || fail "$R: el proceso cambio: antes [$BEFORE], despues [$AFTER]"
    BODY="$(fetch)"
    [ "$BODY" = "r1:hello world" ] || fail "$R: la app dejo de responder como antes: [$BODY]"
    echo "  $R: falla antes de pm2 delete; el proceso sigue online (pid ${BEFORE%%:*}), sin mostrar el valor: PASS"
  done

  echo "ALL PASS"
'
