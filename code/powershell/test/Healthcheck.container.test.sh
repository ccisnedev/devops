#!/usr/bin/env bash
# Prueba de comportamiento de Healthcheck.sh en un contenedor limpio, contra un servidor HTTP de
# respuestas a medida en 127.0.0.1 (ADR 0027 §6). El script es el mismo del despliegue y del
# rollback de Publish-NodeApi y del despliegue de Publish-DartApi.
#
# Tope de cada intento:
#   1. una app que responde 200: pasa al primer intento
#   2. una app que acepta la conexión y no responde: cada intento se corta en su tope, cuenta como
#      fallido y se reintenta; el script termina con error, sin colgarse
#   3. la primera petición no responde y la siguiente sí: el intento cortado se reintenta y pasa
#   4. un 200 cuyo cuerpo no termina: no pasa
#   5. sin __TIMEOUT__, el tope de omisión es 10 s
# Sin proxy (el healthcheck es de la app en 127.0.0.1, no de lo que haya en el camino):
#   6. con http_proxy o ALL_PROXY en el entorno, la petición no pasa por el proxy: la app responde
#      503 y el proxy 200, y el healthcheck falla
#   7. con http_proxy, el cuerpo que devuelve (RETURN_BODY=1) es el de la app
# Código HTTP (se exige 2xx y no se siguen redirecciones):
#   8. 201 y 204 pasan, y el OK dice el código
#   9. 301 y 302 fallan, y el error dice el código recibido y que se exige 2xx
#  10. un 302 con el cuerpo del release (RETURN_BODY=1) falla igual, sin devolver el cuerpo
#  11. un 500 falla y dice HTTP 500
#
# Uso: bash Healthcheck.container.test.sh [ruta-a-Private/scripts]
# Requiere: docker.
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="node:22-bookworm"   # trae node (el servidor de prueba) y curl (el del healthcheck)
echo "Scripts dir: $SCRIPTS_DIR"

docker run -i --rm -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -s <<'CONTAINER'
set -uo pipefail

cat > /tmp/app.js <<'JS'
// La app: una ruta por respuesta. Las /hang-once-* no responden la primera petición.
const http = require('http');
const seen = new Map();
const j = (s, code, obj, h = {}) => { s.writeHead(code, Object.assign({ 'content-type': 'application/json' }, h)); s.end(JSON.stringify(obj)); };
http.createServer((q, s) => {
  if (q.url.startsWith('/hang-once-')) {
    const n = (seen.get(q.url) || 0) + 1; seen.set(q.url, n);
    if (n === 1) return;
    return j(s, 200, { via: 'app' });
  }
  switch (q.url) {
    case '/ok': return j(s, 200, { status: 'ok', via: 'app', release: 'r1' });
    case '/hang': return;                                   // acepta y no responde nunca
    case '/slow-body': s.writeHead(200, { 'content-type': 'application/json' }); s.write('{"via":'); return;
    case '/down': return j(s, 503, { via: 'app' });
    case '/created': return j(s, 201, { status: 'ok', via: 'app' });
    case '/empty': s.writeHead(204); return s.end();
    case '/moved': return j(s, 301, { status: 'ok', via: 'app', release: 'r1' }, { location: '/ok' });
    case '/found': return j(s, 302, { status: 'ok', via: 'app', release: 'r1' }, { location: '/ok' });
    case '/error': return j(s, 500, { via: 'app', release: 'r1' });
    default: return j(s, 404, {});
  }
}).listen(3995, '127.0.0.1');
// Un proxy HTTP que responde 200 a todo, por su cuenta.
http.createServer((q, s) => j(s, 200, { status: 'ok', via: 'proxy', release: 'r1' })).listen(3996, '127.0.0.1');
JS
node /tmp/app.js &
for i in $(seq 1 50); do curl -s -o /dev/null http://127.0.0.1:3995/ok && curl -s -o /dev/null http://127.0.0.1:3996/ && break; sleep 0.1; done

FAILS=0
check() { # $1 descripción  $2 condición (0 = ok)
    if [ "$2" -eq 0 ]; then echo "  ok: $1"
    else echo "  FAIL: $1"; echo "        código: $RC; ${SECS}s; salida:"; printf '%s\n' "$OUT" | sed 's/^/          /'; FAILS=$((FAILS + 1)); fi
}
# hc <ruta> <intentos> <intervalo> <tope por intento, '' = el de omisión> <RETURN_BODY> [VAR=valor...]:
# deja la salida en OUT, el código en RC y los segundos en SECS. Un corte externo a los 40 s
# (código 124) es un healthcheck colgado.
hc() {
    local path="$1" retries="$2" interval="$3" max="$4" body="$5"; shift 5
    local -a sub=(-e "s#__HEALTHURL__#http://127.0.0.1:3995$path#g" -e "s/__RETRIES__/$retries/g"
                  -e "s/__INTERVAL__/$interval/g" -e "s/__RETURN_BODY__/$body/g")
    [ -n "$max" ] && sub+=(-e "s/__TIMEOUT__/$max/g")
    sed "${sub[@]}" /scripts/Healthcheck.sh > /tmp/hc.sh
    local t0; t0=$(date +%s%N)
    OUT="$(env "$@" timeout 40 bash /tmp/hc.sh 2>&1)"; RC=$?
    SECS=$(( ($(date +%s%N) - t0) / 1000000000 ))
}
has() { printf '%s\n' "$OUT" | grep -qF -- "$1"; }
body() { printf '%s\n' "$OUT" | sed -n 's/^HEALTH:body://p' | base64 -d; }

echo "==> tope de cada intento"
hc /ok 3 1 '' 0
check "1. 200: pasa al primer intento" "$([ "$RC" -eq 0 ] && has 'OK - Servidor respondiendo'; echo $?)"

hc /hang 2 1 2 0
check "2. acepta y no responde: termina con error, sin colgarse (2 intentos de 2 s y 1 s de espera)" \
    "$([ "$RC" -ne 0 ] && [ "$RC" -ne 124 ] && [ "$SECS" -le 8 ]; echo $?)"
check "2. el intento cortado cuenta como fallido, se reintenta y el error lo dice" \
    "$(has 'Intento 1/2 falló' && has 'sin respuesta completa en 2s' && has 'ERROR: Healthcheck falló después de 2 intentos'; echo $?)"

hc /hang-once-a 3 1 2 0
check "3. la primera petición no responde y la siguiente sí: pasa en el segundo intento" \
    "$([ "$RC" -eq 0 ] && has 'Intento 1/3 falló' && has 'OK - Servidor respondiendo'; echo $?)"

hc /slow-body 1 1 2 0
check "4. un 200 cuyo cuerpo no termina: no pasa" "$([ "$RC" -ne 0 ] && [ "$RC" -ne 124 ] && ! has 'OK - Servidor'; echo $?)"

hc /hang 1 1 '' 0
check "5. sin __TIMEOUT__ el tope es 10 s" "$([ "$RC" -ne 0 ] && [ "$RC" -ne 124 ] && [ "$SECS" -ge 9 ] && [ "$SECS" -le 14 ]; echo $?)"

echo "==> sin proxy"
PROXY=http://127.0.0.1:3996
hc /down 1 1 2 0 http_proxy=$PROXY
check "6. con http_proxy, la app responde 503 (el proxy, 200): falla" "$([ "$RC" -ne 0 ] && ! has 'OK - Servidor'; echo $?)"
hc /down 1 1 2 0 ALL_PROXY=$PROXY
check "6. con ALL_PROXY, lo mismo" "$([ "$RC" -ne 0 ] && ! has 'OK - Servidor'; echo $?)"
hc /down 1 1 2 0 all_proxy=$PROXY HTTP_PROXY=$PROXY
check "6. con all_proxy y HTTP_PROXY, lo mismo" "$([ "$RC" -ne 0 ] && ! has 'OK - Servidor'; echo $?)"
hc /ok 1 1 2 1 http_proxy=$PROXY
check "7. con http_proxy, el cuerpo que devuelve es el de la app" "$([ "$RC" -eq 0 ] && body | grep -q '"via":"app"'; echo $?)"

echo "==> código HTTP"
hc /created 1 1 2 0
check "8. 201 pasa y el OK dice el código" "$([ "$RC" -eq 0 ] && has 'OK - Servidor respondiendo correctamente (HTTP 201)'; echo $?)"
hc /empty 1 1 2 0
check "8. 204 pasa" "$([ "$RC" -eq 0 ] && has '(HTTP 204)'; echo $?)"
for c in 301:/moved 302:/found; do
    hc "${c#*:}" 2 1 2 0
    check "9. ${c%%:*} falla, se reintenta y el error dice el código y que se exige 2xx" \
        "$([ "$RC" -ne 0 ] && ! has 'OK - Servidor' && has "Intento 1/2 falló: respondió HTTP ${c%%:*}" && has 'se exige 2xx' \
            && has "ERROR: Healthcheck falló después de 2 intentos; el último: respondió HTTP ${c%%:*}"; echo $?)"
done
hc /found 1 1 2 1
check "10. un 302 con el cuerpo del release falla y no devuelve el cuerpo" "$([ "$RC" -ne 0 ] && ! has 'HEALTH:body:'; echo $?)"
hc /error 1 1 2 0
check "11. 500 falla y dice HTTP 500" "$([ "$RC" -ne 0 ] && has 'respondió HTTP 500'; echo $?)"

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS caso(s) fallaron."; exit 1; fi
echo "Todo en verde."
CONTAINER
