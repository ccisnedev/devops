#!/usr/bin/env bash
# Prueba de comportamiento de Manage-NodeProcess.sh (pm2 + ecosystem) en un contenedor limpio.
# Regresion de ccisnedev/devops#110: el app debe quedar registrado en pm2 con el symlink
# 'current', no con el directorio fisico del release.
#
# Sin cwd en el ecosystem, pm2 resuelve cwd y script contra process.cwd() del CLI, y Node lo
# entrega ya resuelto (getcwd). El deploy funciona igual (delete + start), pero el proceso queda
# anclado: tras cambiar 'current' a otro release, 'pm2 restart' y 'pm2 resurrect' siguen
# corriendo el release viejo, sin ningun aviso.
#
# Casos:
#   1. ecosystem.config.json CON cwd=current (lo que genera New-Pm2EcosystemJson -WorkingDir):
#      pm_cwd = .../current y un 'pm2 restart' tras el swap corre el release nuevo.
#   2. ecosystem.config.js escrito a mano SIN cwd (#148): el script falla con 7 ANTES de
#      'pm2 delete', nombra el app y las dos correcciones, y el proceso que corria sigue
#      corriendo (lo que ve un rollback a un release desplegado antes de esta regla).
#   3. un ecosystem con varias apps, una con cwd = __dirname (el release fisico): falla, nombra
#      solo esa y no arranca ninguna.
#   4. ecosystem.config.json CON cwd=current: la salida no tiene ningun ERROR.
#   5. la vuelta automatica de un rollback (__ECOSYSTEM_CHECK__=warn) con un ecosystem sin cwd:
#      avisa (AVISO) y arranca igual; el release de origen no puede quedar sin arrancar.
#   6. cwd en current pero el script absoluto en el release fisico (path.join(__dirname, ...)):
#      pm2 guardaria esa ruta (pm_exec_path), asi que falla con 7.
#   7. un .cjs que lanza un error al cargarse: falla con 8 (no se pudo evaluar) antes de tocar pm2.
#   8. un ecosystem.config.json con BOM y comentarios, como lo acepta pm2: arranca.
#
# Uso: bash ManageNodeProcessPm2CwdCurrent.container.test.sh [ruta-a-Private/scripts]
# Requiere: docker. CONTAINER_NAME (opcional) le da nombre al contenedor.
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="node:22-bookworm-slim"
echo "Scripts dir: $SCRIPTS_DIR"

docker run --rm ${CONTAINER_NAME:+--name "$CONTAINER_NAME"} -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -euo pipefail -c '
  command -v curl >/dev/null 2>&1 || { apt-get update -qq >/dev/null && apt-get install -y -qq curl >/dev/null; }
  npm install -g pm2 >/dev/null 2>&1

  # Dos releases con el mismo server.js; solo cambia MARKER. La letra que responde el proceso
  # vivo dice desde que release corre.
  mk_app() {
    local app="$1" port="$2"
    for R in A B; do
      D="/opt/app/$app/releases/rel$R"
      mkdir -p "$D"
      printf "%s" "$R" > "$D/MARKER"
      cat > "$D/server.js" <<EOF
const fs = require("fs");
const marker = fs.readFileSync(require("path").join(__dirname, "MARKER"), "utf8").trim();
require("http").createServer((_, res) => res.end(marker)).listen($port, "127.0.0.1");
EOF
      : > "$D/.env"
    done
    ln -sfn "/opt/app/$app/releases/relA" "/opt/app/$app/current"
  }

  run_manage() { # $1 app  $2 port  [$3 enforce|warn] -> salida del script en /tmp/<app>.out
    local app="$1" port="$2"
    sed -e "s/__NAME__/$app/g" -e "s/__PROCESS_MANAGER__/pm2/g" -e "s/__ECOSYSTEM_CHECK__/${3:-enforce}/g" \
        -e "s#__ENTRY_PATH__#/opt/app/$app/current/server.js#g" \
        -e "s#__WORKING_DIR__#/opt/app/$app/current#g" \
        -e "s#__ENV_FILE__#/opt/app/$app/current/.env#g" \
        -e "s/__PORT__/$port/g" -e "s/__USER__/root/g" \
        /scripts/Manage-NodeProcess.sh > "/tmp/manage-$app.sh"
    local rc=0
    bash "/tmp/manage-$app.sh" > "/tmp/$app.out" 2>&1 || rc=$?
    if [ "$rc" != 0 ]; then cat "/tmp/$app.out" >&2; fi
    return "$rc"
  }

  pm_cwd() {
    pm2 jlist | node -e "for (const p of JSON.parse(require(\"fs\").readFileSync(0))) if (p.name === process.argv[1]) console.log(p.pm2_env.pm_cwd)" "$1"
  }

  # ── 1. JSON con cwd=current ──
  mk_app json 3991
  for R in A B; do
    echo "{\"apps\":[{\"name\":\"json\",\"script\":\"server.js\",\"cwd\":\"/opt/app/json/current\"}]}" \
      > "/opt/app/json/releases/rel$R/ecosystem.config.json"
  done
  run_manage json 3991
  [ "$(pm_cwd json)" = "/opt/app/json/current" ] || { echo "FAIL 1: pm_cwd=[$(pm_cwd json)], esperaba /opt/app/json/current" >&2; exit 1; }
  echo "  1a. ecosystem con cwd=current -> pm_cwd=current: PASS"
  ln -sfn /opt/app/json/releases/relB /opt/app/json/current
  pm2 restart json >/dev/null; sleep 2
  GOT="$(curl -s http://127.0.0.1:3991)"
  [ "$GOT" = "B" ] || { echo "FAIL 1b: tras swap + pm2 restart sirve [$GOT], esperaba B" >&2; exit 1; }
  echo "  1b. swap de current + pm2 restart -> corre el release nuevo: PASS"

  # ── 2. .js a mano sin cwd: falla antes de pm2 delete, el proceso que corria sigue ──
  mk_app legacy 3992
  echo "module.exports = { apps: [{ name: \"legacy\", script: \"server.js\", cwd: \"/opt/app/legacy/current\" }] };" \
    > /opt/app/legacy/releases/relA/ecosystem.config.js
  run_manage legacy 3992
  [ "$(curl -s http://127.0.0.1:3992)" = "A" ] || { echo "FAIL 2: el app legacy no arranco desde A" >&2; exit 1; }
  PID_A="$(pm2 pid legacy)"
  echo "module.exports = { apps: [{ name: \"legacy\", script: \"server.js\" }] };" \
    > /opt/app/legacy/releases/relB/ecosystem.config.js
  ln -sfn /opt/app/legacy/releases/relB /opt/app/legacy/current
  rc=0; run_manage legacy 3992 2>/dev/null || rc=$?
  [ "$rc" = "7" ] || { echo "FAIL 2a: esperaba exit 7, fue $rc. Salida:" >&2; cat /tmp/legacy.out >&2; exit 1; }
  echo "  2a. ecosystem .js sin cwd -> exit 7: PASS"
  grep -q "legacy: sin cwd" /tmp/legacy.out && grep -q "declare cwd: ./opt/app/legacy/current" /tmp/legacy.out \
    && grep -q "runtime.processes" /tmp/legacy.out \
    || { echo "FAIL 2b: el mensaje no nombra el app y las dos correcciones. Salida:" >&2; cat /tmp/legacy.out >&2; exit 1; }
  echo "  2b. el mensaje nombra el app y las dos correcciones: PASS"
  [ "$(pm2 pid legacy)" = "$PID_A" ] && [ "$(curl -s http://127.0.0.1:3992)" = "A" ] \
    || { echo "FAIL 2c: el proceso que corria se toco (pid $(pm2 pid legacy), antes $PID_A)" >&2; exit 1; }
  echo "  2c. pm2 no se toco: el proceso de A sigue corriendo: PASS"

  # ── 3. varias apps, solo una sin cwd en current: falla y nombra solo esa ──
  mk_app multi 3993
  cat > /opt/app/multi/releases/relA/ecosystem.config.cjs <<EOF
module.exports = { apps: [
  { name: "multi-api", script: "server.js", cwd: "/opt/app/multi/current" },
  { name: "multi-jobs", script: "server.js", cwd: __dirname }
] };
EOF
  rc=0; run_manage multi 3993 2>/dev/null || rc=$?
  [ "$rc" = "7" ] || { echo "FAIL 3a: esperaba exit 7, fue $rc" >&2; cat /tmp/multi.out >&2; exit 1; }
  grep -q "multi-jobs: cwd \"/opt/app/multi/releases/relA\"" /tmp/multi.out && ! grep -q "multi-api:" /tmp/multi.out \
    || { echo "FAIL 3b: no nombra solo la app sin cwd. Salida:" >&2; cat /tmp/multi.out >&2; exit 1; }
  if pm2 describe multi-api >/dev/null 2>&1; then echo "FAIL 3c: arranco alguna app" >&2; exit 1; fi
  echo "  3.  varias apps, una con cwd en el release (__dirname) -> falla, nombra solo esa y no arranca nada: PASS"

  # ── 4. JSON con cwd=current: sin errores ──
  if grep -q "ERROR" /tmp/json.out; then echo "FAIL 4: error con cwd=current:" >&2; cat /tmp/json.out >&2; exit 1; fi
  echo "  4.  ecosystem con cwd=current -> sin errores: PASS"

  # ── 5. la vuelta de un rollback (warn): el ecosystem sin cwd de B avisa y arranca igual ──
  rc=0; run_manage legacy 3992 warn 2>/dev/null || rc=$?
  [ "$rc" = 0 ] || { echo "FAIL 5a: en modo warn esperaba exit 0, fue $rc" >&2; cat /tmp/legacy.out >&2; exit 1; }
  grep -q "AVISO: ecosystem.config.js no declara un cwd" /tmp/legacy.out && grep -q "Se arranca igual" /tmp/legacy.out \
    || { echo "FAIL 5b: no avisa. Salida:" >&2; cat /tmp/legacy.out >&2; exit 1; }
  sleep 1
  [ "$(curl -s http://127.0.0.1:3992)" = "B" ] || { echo "FAIL 5c: en modo warn no arranco B" >&2; exit 1; }
  echo "  5.  modo warn (vuelta de un rollback) -> avisa y arranca: PASS"
  pm2 delete legacy >/dev/null 2>&1 || true

  # ── 6. cwd en current, script absoluto en el release fisico: falla con 7 ──
  mk_app abs 3994
  echo "module.exports = { apps: [{ name: \"abs\", cwd: \"/opt/app/abs/current\", script: require(\"path\").join(__dirname, \"server.js\") }] };" \
    > /opt/app/abs/releases/relA/ecosystem.config.js
  rc=0; run_manage abs 3994 2>/dev/null || rc=$?
  [ "$rc" = "7" ] || { echo "FAIL 6a: esperaba exit 7, fue $rc" >&2; cat /tmp/abs.out >&2; exit 1; }
  grep -q "abs: script \"/opt/app/abs/releases/relA/server.js\" dentro de releases/" /tmp/abs.out \
    || { echo "FAIL 6b: no nombra el script. Salida:" >&2; cat /tmp/abs.out >&2; exit 1; }
  if pm2 describe abs >/dev/null 2>&1; then echo "FAIL 6c: arranco la app" >&2; exit 1; fi
  echo "  6.  script absoluto en releases/ (path.join(__dirname, ...)) -> exit 7: PASS"

  # ── 7. un .cjs que lanza un error: exit 8 antes de tocar pm2 ──
  mk_app boom 3995
  echo "throw new Error(\"falta una variable del ecosystem\");" > /opt/app/boom/releases/relA/ecosystem.config.cjs
  rc=0; run_manage boom 3995 2>/dev/null || rc=$?
  [ "$rc" = "8" ] || { echo "FAIL 7a: esperaba exit 8, fue $rc" >&2; cat /tmp/boom.out >&2; exit 1; }
  grep -q "no se pudo evaluar ecosystem.config.cjs.*falta una variable del ecosystem" /tmp/boom.out \
    || { echo "FAIL 7b: no dice por que. Salida:" >&2; cat /tmp/boom.out >&2; exit 1; }
  grep -q "pm2 no se tocó" /tmp/boom.out || { echo "FAIL 7c: no dice que pm2 no se toco" >&2; exit 1; }
  echo "  7.  ecosystem que lanza un error -> exit 8, pm2 no se toca: PASS"

  # ── 8. .json con BOM y comentarios, como lo carga pm2: arranca ──
  mk_app bom 3996
  printf "\xef\xbb\xbf{\n  // la api\n  \"apps\": [ { \"name\": \"bom\", \"script\": \"server.js\", \"cwd\": \"/opt/app/bom/current\", }, ],\n}\n" \
    > /opt/app/bom/releases/relA/ecosystem.config.json
  run_manage bom 3996
  [ "$(pm_cwd bom)" = "/opt/app/bom/current" ] || { echo "FAIL 8: pm_cwd=[$(pm_cwd bom)]" >&2; cat /tmp/bom.out >&2; exit 1; }
  echo "  8.  .json con BOM y comentarios -> pm2 lo carga y la revision lo acepta: PASS"

  pm2 delete all >/dev/null 2>&1 || true
'
echo "ALL PM2-CWD-CURRENT CONTAINER TESTS PASSED"
