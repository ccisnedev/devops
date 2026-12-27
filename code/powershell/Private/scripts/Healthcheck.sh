#!/bin/bash
# Healthcheck.sh
# Verifica que el servidor HTTP responde correctamente en el endpoint de health
#
# Variables reemplazadas por PowerShell:
#   __HEALTHURL__   : URL completa del healthcheck (ej: http://127.0.0.1:4321/health)
#   __RETRIES__     : (opcional) numero de intentos (default 6)
#   __INTERVAL__    : (opcional) segundos entre intentos (default 2)
#   __RETURN_BODY__ : (opcional) 1 = imprimir además el cuerpo de la respuesta que pasó, en una
#                     línea HEALTH:body:<base64> (hasta 64 KiB), para leer health.releaseField.
#                     Sin reemplazar, o cualquier otro valor: no se imprime.

set -e

tries=0
max_tries="__RETRIES__"
case "$max_tries" in ''|*[!0-9]*) max_tries=6;; esac
sleep_time="__INTERVAL__"
case "$sleep_time" in ''|*[!0-9]*) sleep_time=2;; esac
return_body="__RETURN_BODY__"
body_file=/dev/null
if [ "$return_body" = 1 ]; then
    body_file="$(mktemp)"
    trap 'rm -f "$body_file"' EXIT
fi

echo "Verificando health endpoint: __HEALTHURL__"

until [ $tries -ge $max_tries ]
do
    if curl -fsS '__HEALTHURL__' -o "$body_file" >/dev/null 2>&1; then
        echo "OK - Servidor respondiendo correctamente"
        if [ "$return_body" = 1 ]; then
            printf 'HEALTH:body:%s\n' "$(head -c 65536 "$body_file" | base64 -w0)"
        fi
        exit 0
    fi

    tries=$((tries+1))

    if [ $tries -lt $max_tries ]; then
        echo "Intento $tries/$max_tries falló. Reintentando en ${sleep_time}s..."
        sleep $sleep_time
    fi
done

echo "ERROR: Healthcheck falló después de $max_tries intentos" >&2
exit 1
