#!/usr/bin/env bash
# ADR 0005 — Behavioral test of Install-NodeApi.sh block 4a (generated ecosystem.config.json)
# in a clean Linux container (Docker). Publish-NodeApi renders the ecosystem from publish.yaml
# and stages it at /tmp/<NAME>.ecosystem.json (same rail as the .env); the installer must copy
# it into the release as ecosystem.config.json. Opt-in: if not staged, none is created.
#
# #148: antes de mover 'current', cada app del ecosystem del release (generado o versionado en el
# tarball) tiene que tener su cwd en 'current'. Si no, sale con 7 (8 si no se pudo evaluar), y
# 'current' y el historial quedan como estaban. Con __PROCESS_MANAGER__=systemd el archivo no se
# usa y no se revisa.
#
# Usage: bash InstallNodeApiEcosystem.container.test.sh [path-to-Private/scripts]
# Requires: docker. CONTAINER_NAME (opcional) le da nombre al contenedor.
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="node:22-bookworm-slim"
echo "Scripts dir: $SCRIPTS_DIR"

docker run --rm ${CONTAINER_NAME:+--name "$CONTAINER_NAME"} -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -euo pipefail -c '
  mkdir -p /opt/app/demo

  # Fake SOURCE project + tarball.
  mkdir -p /tmp/fake
  echo "const http=require(\"http\");http.createServer((_,r)=>r.end(\"ok\")).listen(8080);" > /tmp/fake/server.js
  echo "{\"name\":\"demo\",\"version\":\"1.0.0\"}" > /tmp/fake/package.json

  render_install() {  # $1 = release id, $2 = sha, $3 = process manager (default pm2); output in /tmp/install.out
    local files=(server.js package.json)
    [ -f /tmp/fake/ecosystem.config.js ] && files+=(ecosystem.config.js)
    tar -czf "/tmp/demo-$1.tar.gz" -C /tmp/fake "${files[@]}"
    printf "PORT=8080\n" > /tmp/demo.env.production
    sed -e "s/__NAME__/demo/g" -e "s/__VERSION__/1.0.0/g" -e "s#__REMOTE_ROOT__#/opt/app#g" \
        -e "s/__NODE_VERSION__/>=18/g" -e "s/__USER__/root/g" -e "s/__USE_SUDO__/0/g" \
        -e "s#__ENTRYPOINT__#server.js#g" -e "s/__RELEASE_ID__/$1/g" -e "s/__GIT_SHA__/$2/g" \
        -e "s/__PROCESS_MANAGER__/${3:-pm2}/g" \
        /scripts/Install-NodeApi.sh | cat /scripts/Release-Lib.sh - > /tmp/install.sh
    bash /tmp/install.sh >/tmp/install.out 2>&1
  }

  # ── Case 1: ecosystem staged -> copiado como ecosystem.config.json ──
  echo "{ \"apps\": [ { \"name\": \"demo\", \"script\": \"server.js\", \"cwd\": \"/opt/app/demo/current\" } ] }" > /tmp/demo.ecosystem.json
  render_install "v1.0.0+aaa1111" "aaa1111"
  REL1="/opt/app/demo/releases/v1.0.0+aaa1111"
  if [ ! -f "$REL1/ecosystem.config.json" ]; then
    echo "FAIL: no se copio ecosystem.config.json al release" >&2; exit 1
  fi
  grep -q "\"name\": \"demo\"" "$REL1/ecosystem.config.json" || { echo "FAIL: contenido del ecosystem no coincide" >&2; exit 1; }
  [ ! -f /tmp/demo.ecosystem.json ] || { echo "FAIL: el staged /tmp/demo.ecosystem.json no se limpio" >&2; exit 1; }
  echo "  ecosystem staged -> copiado + limpiado: PASS"

  # ── Case 2: sin staging -> NO se crea (opt-in, retrocompat) ──
  render_install "v1.0.0+bbb2222" "bbb2222"
  REL2="/opt/app/demo/releases/v1.0.0+bbb2222"
  if [ -f "$REL2/ecosystem.config.json" ]; then
    echo "FAIL: se creo ecosystem.config.json sin staging (deberia ser opt-in)" >&2; exit 1
  fi
  echo "  sin staging -> no se crea (opt-in): PASS"

  # ── Caso 3 (#148): ecosystem generado sin cwd -> exit 7, current y el historial no cambian ──
  HIST_BEFORE="$(wc -l < /opt/app/demo/.macss/history)"
  echo "{ \"apps\": [ { \"name\": \"demo\", \"script\": \"server.js\" } ] }" > /tmp/demo.ecosystem.json
  rc=0; render_install "v1.0.0+ccc3333" "ccc3333" || rc=$?
  [ "$rc" = 7 ] || { echo "FAIL: esperaba exit 7, fue $rc" >&2; cat /tmp/install.out >&2; exit 1; }
  [ "$(basename "$(readlink /opt/app/demo/current)")" = "v1.0.0+bbb2222" ] || { echo "FAIL: current se movio" >&2; exit 1; }
  [ "$(wc -l < /opt/app/demo/.macss/history)" = "$HIST_BEFORE" ] || { echo "FAIL: se escribio el historial" >&2; exit 1; }
  grep -q "demo: sin cwd" /tmp/install.out && grep -q "No se movió .current. (sigue en v1.0.0+bbb2222" /tmp/install.out \
    || { echo "FAIL: el mensaje no nombra el app o no dice que current sigue" >&2; cat /tmp/install.out >&2; exit 1; }
  echo "  ecosystem sin cwd -> exit 7, current y el historial no cambian: PASS"

  # ── Caso 4 (#148): un ecosystem.config.js versionado en el tarball, con el cwd en el release ──
  echo "module.exports = { apps: [ { name: \"demo\", script: \"server.js\", cwd: __dirname } ] };" > /tmp/fake/ecosystem.config.js
  rc=0; render_install "v1.0.0+ddd4444" "ddd4444" || rc=$?
  [ "$rc" = 7 ] || { echo "FAIL: esperaba exit 7 con el .js versionado, fue $rc" >&2; cat /tmp/install.out >&2; exit 1; }
  grep -q "demo: cwd \"/opt/app/demo/releases/v1.0.0+ddd4444\"" /tmp/install.out \
    || { echo "FAIL: no nombra el cwd del release" >&2; cat /tmp/install.out >&2; exit 1; }
  [ "$(basename "$(readlink /opt/app/demo/current)")" = "v1.0.0+bbb2222" ] || { echo "FAIL: current se movio" >&2; exit 1; }
  echo "  ecosystem.config.js con cwd = __dirname (el release fisico) -> exit 7: PASS"

  # ── Caso 5: systemd no usa el archivo: no se revisa ──
  render_install "v1.0.0+eee5555" "eee5555" systemd || { echo "FAIL: systemd no deberia revisar el ecosystem" >&2; cat /tmp/install.out >&2; exit 1; }
  [ "$(basename "$(readlink /opt/app/demo/current)")" = "v1.0.0+eee5555" ] || { echo "FAIL: current no se movio con systemd" >&2; exit 1; }
  echo "  systemd -> el ecosystem no se revisa: PASS"

  # ── Caso 6: el .js con cwd en current -> instala ──
  echo "module.exports = { apps: [ { name: \"demo\", script: \"server.js\", cwd: \"/opt/app/demo/current\" } ] };" > /tmp/fake/ecosystem.config.js
  render_install "v1.0.0+fff6666" "fff6666" || { echo "FAIL: un .js con cwd en current deberia instalar" >&2; cat /tmp/install.out >&2; exit 1; }
  [ "$(basename "$(readlink /opt/app/demo/current)")" = "v1.0.0+fff6666" ] || { echo "FAIL: current no se movio" >&2; exit 1; }
  echo "  ecosystem.config.js con cwd en current -> instala: PASS"

  # ── Caso 7: un .js que lanza un error -> exit 8, current no cambia ──
  echo "throw new Error(\"boom\");" > /tmp/fake/ecosystem.config.js
  rc=0; render_install "v1.0.0+ggg7777" "ggg7777" || rc=$?
  [ "$rc" = 8 ] || { echo "FAIL: esperaba exit 8, fue $rc" >&2; cat /tmp/install.out >&2; exit 1; }
  [ "$(basename "$(readlink /opt/app/demo/current)")" = "v1.0.0+fff6666" ] || { echo "FAIL: current se movio" >&2; exit 1; }
  echo "  ecosystem que no se puede evaluar -> exit 8, current no cambia: PASS"

  echo "ALL PASS"
'
