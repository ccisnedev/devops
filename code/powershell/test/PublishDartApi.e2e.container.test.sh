#!/usr/bin/env bash
# ADR 0022 — Prueba de comportamiento de los scripts remotos de Publish-DartApi, en contenedores
# limpios. Los scripts (Install-NodeApi.sh, Manage-NodeProcess.sh, Healthcheck.sh) se renderizan
# con los mismos placeholders que usa el cmdlet.
#
# Un binario nativo se simula con un ejecutable sin extension ('bin/server') que lleva shebang:
# lo que importa aqui no es el lenguaje del binario sino como se instala y se arranca.
#
# Caso A (imagen SIN node): Install con __NODE_VERSION__=none no exige Node, deja bin/server
#   ejecutable aunque el tarball lo traiga 0644, toma el .env del tarball (modo 600) sin el
#   WARNING de "no se encontro .env", y escribe RELEASE.
# Caso B (imagen con node + pm2): Manage con __INTERPRETER__=none registra el app en pm2 sin
#   interprete y con cwd = current, la app lee su .env del directorio de trabajo, y el health
#   responde en {basePath}/health. Un segundo despliegue (otro release) reemplaza el primero.
# Caso C: el health respeta __RETRIES__ (falla tras N intentos sin app).
#
# Uso: bash PublishDartApi.e2e.container.test.sh [ruta-a-Private/scripts]
# Requiere: docker.
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
echo "Scripts dir: $SCRIPTS_DIR"

# ── Caso A: instalacion sin Node ──────────────────────────────────────────────────────────────
docker run --rm -v "$SCRIPTS_DIR:/scripts:ro" debian:bookworm-slim bash -euo pipefail -c '
  if command -v node >/dev/null 2>&1; then echo "FAIL A0: la imagen no deberia tener node" >&2; exit 1; fi

  mkdir -p /tmp/fake/bin && printf "#!/bin/sh\necho hi\n" > /tmp/fake/bin/server && chmod 644 /tmp/fake/bin/server
  printf "PORT=4321\nSECRET=abc\n" > /tmp/fake/.env
  REL="v1.0.0+abc1234"
  tar -czf "/tmp/myapi-$REL.tar.gz" -C /tmp/fake bin .env

  render_install() { # $1 sharedPaths  $2 env en el tarball (1|0)
    sed -e "s/__NAME__/myapi/g" -e "s/__VERSION__/1.0.0/g" -e "s#__REMOTE_ROOT__#/opt/app#g" \
        -e "s/__NODE_VERSION__/none/g" -e "s/__USER__/root/g" -e "s/__USE_SUDO__/0/g" \
        -e "s#__ENTRYPOINT__#bin/server#g" -e "s/__RELEASE_ID__/$REL/g" -e "s/__GIT_SHA__/abc1234/g" \
        -e "s/__SHARED_PATHS__/$1/g" -e "s/__EXECUTABLE__/1/g" -e "s/__ENV_IN_TARBALL__/$2/g" \
        -e "s/__CMDLET__/Publish-DartApi/g" \
        /scripts/Install-NodeApi.sh | cat /scripts/Release-Lib.sh - > /tmp/install.sh
  }
  render_install "" 1
  bash /tmp/install.sh > /tmp/install.out 2>&1 || { cat /tmp/install.out >&2; exit 1; }

  D="/opt/app/myapi/releases/$REL"
  test -x "$D/bin/server"                                    || { echo "FAIL A1: bin/server no es ejecutable" >&2; exit 1; }
  [ "$(readlink -f /opt/app/myapi/current)" = "$D" ]         || { echo "FAIL A2: current no apunta al release" >&2; exit 1; }
  grep -q "^SECRET=abc$" /opt/app/myapi/current/.env         || { echo "FAIL A3: .env no llego del tarball" >&2; exit 1; }
  [ "$(stat -c %a "$D/.env")" = "600" ]                      || { echo "FAIL A4: .env deberia ser 600" >&2; exit 1; }
  grep -q "^sha=abc1234$" "$D/RELEASE"                       || { echo "FAIL A5: falta RELEASE" >&2; exit 1; }
  if grep -q "WARNING" /tmp/install.out; then echo "FAIL A6: WARNING espurio:" >&2; cat /tmp/install.out >&2; exit 1; fi
  grep -q "no requerido" /tmp/install.out                    || { echo "FAIL A7: no dijo que Node no se requiere" >&2; exit 1; }
  echo "  A. install sin Node, binario ejecutable, .env del tarball: PASS"

  # .env como sharedPath: no viaja en el tarball, se enlaza desde shared/ (ADR 0014)
  tar -czf "/tmp/myapi-$REL.tar.gz" -C /tmp/fake bin
  mkdir -p /opt/app/myapi/shared && printf "PORT=5555\n" > /opt/app/myapi/shared/.env
  render_install ".env" 0
  bash /tmp/install.sh > /tmp/install2.out 2>&1 || { cat /tmp/install2.out >&2; exit 1; }
  [ -L "$D/.env" ]                                           || { echo "FAIL A8: .env deberia ser symlink a shared/" >&2; exit 1; }
  [ "$(readlink "$D/.env")" = "/opt/app/myapi/shared/.env" ] || { echo "FAIL A9: symlink de .env incorrecto" >&2; exit 1; }
  echo "  A. .env como sharedPath: enlazado desde shared/: PASS"
'

# ── Caso B y C: pm2 sin interprete + health ───────────────────────────────────────────────────
docker run --rm -v "$SCRIPTS_DIR:/scripts:ro" node:22-bookworm-slim bash -euo pipefail -c '
  command -v curl >/dev/null 2>&1 || { apt-get update -qq >/dev/null && apt-get install -y -qq curl >/dev/null; }
  npm install -g pm2 >/dev/null 2>&1

  # El "binario": ejecutable sin extension. Lee ./.env del directorio de trabajo (como la app
  # Dart) y sirve {basePath}/health con el valor de MARKER, para saber desde que release corre.
  mk_release() { # $1 id  $2 marker
    local R="/opt/app/myapi/releases/$1"
    mkdir -p "$R/bin"
    cat > "$R/bin/server" <<EOF
#!/usr/bin/env node
const fs = require("fs");
const env = Object.fromEntries(fs.readFileSync(".env", "utf8").split("\n").filter(Boolean).map(l => l.split("=")));
require("http").createServer((req, res) => {
  if (req.url === "/api/health") { res.writeHead(200); res.end(env.MARKER); } else { res.writeHead(404); res.end(); }
}).listen(Number(env.PORT), "127.0.0.1");
EOF
    chmod +x "$R/bin/server"
    printf "PORT=3995\nMARKER=%s\n" "$2" > "$R/.env"
  }

  render() { # $1 script  $2 out  [sed args...]
    local src="$1" out="$2"; shift 2
    sed "$@" "/scripts/$src" > "$out"
  }

  deploy() { # $1 release id
    ln -sfn "/opt/app/myapi/releases/$1" /opt/app/myapi/current
    render Manage-NodeProcess.sh /tmp/manage.sh \
      -e "s/__NAME__/myapi/g" -e "s/__PROCESS_MANAGER__/pm2/g" \
      -e "s#__ENTRY_PATH__#/opt/app/myapi/current/bin/server#g" \
      -e "s#__WORKING_DIR__#/opt/app/myapi/current#g" \
      -e "s#__ENV_FILE__#/opt/app/myapi/current/.env#g" \
      -e "s/__PORT__/3995/g" -e "s/__USER__/root/g" -e "s/__INTERPRETER__/none/g"
    bash /tmp/manage.sh > /tmp/manage.out 2>&1 || { cat /tmp/manage.out >&2; return 1; }
  }

  pm2field() { # $1 campo de pm2_env
    pm2 jlist | node -e "for (const p of JSON.parse(require(\"fs\").readFileSync(0))) if (p.name === \"myapi\") console.log(p.pm2_env[process.argv[1]])" "$1"
  }

  mk_release relA A
  deploy relA
  [ "$(pm2field exec_interpreter)" = "none" ] || { echo "FAIL B1: exec_interpreter=[$(pm2field exec_interpreter)], esperaba none" >&2; exit 1; }
  [ "$(pm2field pm_cwd)" = "/opt/app/myapi/current" ] || { echo "FAIL B2: pm_cwd=[$(pm2field pm_cwd)]" >&2; exit 1; }
  echo "  B1/B2. pm2: interprete none y cwd = current: PASS"

  render Healthcheck.sh /tmp/health.sh -e "s#__HEALTHURL__#http://127.0.0.1:3995/api/health#g" -e "s/__RETRIES__/4/g" -e "s/__INTERVAL__/1/g"
  bash /tmp/health.sh > /tmp/health.out 2>&1 || { cat /tmp/health.out >&2; echo "FAIL B3: health" >&2; exit 1; }
  [ "$(curl -s http://127.0.0.1:3995/api/health)" = "A" ] || { echo "FAIL B4: la app no leyo el .env de su cwd" >&2; exit 1; }
  echo "  B3/B4. health en /api/health y la app lee su .env del cwd: PASS"

  # Segundo despliegue: otro release, mismo nombre. El registro de pm2 se rehace.
  mk_release relB B
  deploy relB
  render Healthcheck.sh /tmp/health.sh -e "s#__HEALTHURL__#http://127.0.0.1:3995/api/health#g" -e "s/__RETRIES__/4/g" -e "s/__INTERVAL__/1/g"
  bash /tmp/health.sh >/dev/null 2>&1 || { echo "FAIL B5: health tras redeploy" >&2; exit 1; }
  [ "$(curl -s http://127.0.0.1:3995/api/health)" = "B" ] || { echo "FAIL B6: sirve [$(curl -s http://127.0.0.1:3995/api/health)], esperaba B" >&2; exit 1; }
  [ "$(pm2 jlist | node -e "console.log(JSON.parse(require(\"fs\").readFileSync(0)).filter(p => p.name === \"myapi\").length)")" = "1" ] \
    || { echo "FAIL B7: deberia haber un solo app myapi" >&2; exit 1; }
  echo "  B5-B7. redeploy reemplaza el release y deja un solo proceso: PASS"

  # tras swap de current + pm2 restart corre el release anterior (rollback por symlink)
  ln -sfn /opt/app/myapi/releases/relA /opt/app/myapi/current
  pm2 restart myapi --update-env >/dev/null; sleep 2
  [ "$(curl -s http://127.0.0.1:3995/api/health)" = "A" ] || { echo "FAIL B8: el rollback por symlink no tomo efecto" >&2; exit 1; }
  echo "  B8. rollback por symlink + pm2 restart: PASS"
  pm2 delete all >/dev/null 2>&1 || true

  # ── Caso C: el health respeta __RETRIES__ ──
  render Healthcheck.sh /tmp/health.sh -e "s#__HEALTHURL__#http://127.0.0.1:3995/api/health#g" -e "s/__RETRIES__/2/g" -e "s/__INTERVAL__/1/g"
  if bash /tmp/health.sh > /tmp/health2.out 2>&1; then echo "FAIL C1: el health deberia fallar sin app" >&2; exit 1; fi
  grep -q "de 2 intentos" /tmp/health2.out || { echo "FAIL C2: no respeto RETRIES=2:" >&2; cat /tmp/health2.out >&2; exit 1; }
  echo "  C. health con RETRIES=2 falla tras 2 intentos: PASS"
'
echo "ALL PUBLISH-DARTAPI CONTAINER TESTS PASSED"
