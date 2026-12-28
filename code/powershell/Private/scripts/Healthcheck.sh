#!/bin/bash
# Healthcheck.sh
# Verifica que el servidor HTTP responde correctamente en el endpoint de health
#
# Cada intento tiene un tope (__TIMEOUT__ segundos, 10 por omisión; para conectar, 5 o el tope si
# es menor). Una app que acepta la conexión y no responde no cuelga el despliegue ni el rollback:
# el intento se corta, cuenta como fallido y se reintenta como cualquier otro. En el peor caso el
# healthcheck dura intentos x tope + (intentos - 1) x intervalo.
#
# La petición va directa, sin proxy (--noproxy '*'), aunque el entorno del usuario de despliegue
# tenga http_proxy o ALL_PROXY: lo que se verifica es la app que escucha en 127.0.0.1, no lo que
# responda un proxy.
#
# Variables reemplazadas por PowerShell:
#   __HEALTHURL__   : URL completa del healthcheck (ej: http://127.0.0.1:4321/health)
#   __RETRIES__     : (opcional) numero de intentos (default 6)
#   __INTERVAL__    : (opcional) segundos entre intentos (default 2)
#   __TIMEOUT__     : (opcional) tope de cada intento, en segundos (default 10)
#   __RETURN_BODY__ : (opcional) 1 = imprimir además el cuerpo de la respuesta que pasó, en una
#                     línea HEALTH:body:<base64> (hasta 64 KiB), para leer health.releaseField.
#                     Sin reemplazar, o cualquier otro valor: no se imprime.

set -e

tries=0
max_tries="__RETRIES__"
case "$max_tries" in ''|*[!0-9]*) max_tries=6;; esac
sleep_time="__INTERVAL__"
case "$sleep_time" in ''|*[!0-9]*) sleep_time=2;; esac
max_time="__TIMEOUT__"
case "$max_time" in ''|*[!0-9]*) max_time=10;; esac
[ "$max_time" -gt 0 ] || max_time=10
connect_timeout=5
if [ "$max_time" -lt "$connect_timeout" ]; then connect_timeout="$max_time"; fi
return_body="__RETURN_BODY__"
body_file=/dev/null
if [ "$return_body" = 1 ]; then
    body_file="$(mktemp)"
    trap 'rm -f "$body_file"' EXIT
fi

echo "Verificando health endpoint: __HEALTHURL__"

why=''
until [ $tries -ge $max_tries ]
do
    rc=0
    curl -fsS --noproxy '*' --connect-timeout "$connect_timeout" --max-time "$max_time" \
        '__HEALTHURL__' -o "$body_file" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "OK - Servidor respondiendo correctamente"
        if [ "$return_body" = 1 ]; then
            printf 'HEALTH:body:%s\n' "$(head -c 65536 "$body_file" | base64 -w0)"
        fi
        exit 0
    fi
    case "$rc" in
        28) why="sin respuesta completa en ${max_time}s (el tope de cada intento)" ;;
        7)  why="no se pudo conectar" ;;
        52) why="la conexión se cerró sin respuesta" ;;
        56) why="la conexión se cortó" ;;
        *)  why="curl terminó con código $rc" ;;
    esac

    tries=$((tries+1))

    if [ $tries -lt $max_tries ]; then
        echo "Intento $tries/$max_tries falló: $why. Reintentando en ${sleep_time}s..."
        sleep $sleep_time
    fi
done

echo "ERROR: Healthcheck falló después de $max_tries intentos; el último: ${why:-ninguno}" >&2
exit 1
