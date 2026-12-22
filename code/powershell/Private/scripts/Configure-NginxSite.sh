#!/bin/bash
# Configure-NginxSite.sh
# Crea una configuración nginx dedicada para una app web en un puerto específico.
# Solo actúa si la config no existe — nunca sobreescribe configuraciones existentes.
#
# Variables reemplazadas por PowerShell:
#   __NAME__ : nombre del proyecto (usado como nombre de archivo y root)
#   __PORT__ : puerto donde nginx escuchará para esta app
#   __ROUTING__ : (opcional) 'spa' (default: toda ruta desconocida sirve index.html, como
#                 Flutter Web) o 'files' (cada ruta es un archivo: /casos -> casos.html; lo que
#                 no existe es 404, como un export estático de Next.js)
#   __CMDLET__  : (opcional) cmdlet que genera el site, para el comentario (default
#                 Publish-FlutterWeb)

set -e

NAME="__NAME__"
PORT="__PORT__"
ROUTING="__ROUTING__"
case "$ROUTING" in files) ;; *) ROUTING=spa ;; esac
CMDLET="__CMDLET__"
case "$CMDLET" in __*|'') CMDLET="Publish-FlutterWeb" ;; esac

SITES_AVAILABLE="/etc/nginx/sites-available/$NAME"
SITES_ENABLED="/etc/nginx/sites-enabled/$NAME"
WEB_ROOT="/var/www/$NAME/current"

# ─── 1. Verificar si ya existe ──────────────────────────
if [ -f "$SITES_AVAILABLE" ]; then
    echo "Config nginx ya existe: $SITES_AVAILABLE — no se modifica."
    echo "NGINX:EXISTS"
    exit 0
fi

# ─── 2. Verificar que el puerto esté libre ──────────────
if ss -tlnH sport = :$PORT | grep -q .; then
    echo "ERROR: El puerto $PORT ya está en uso:" >&2
    ss -tlnp sport = :$PORT >&2
    exit 1
fi

# ─── 3. Crear configuración ─────────────────────────────
echo "Creando configuración nginx: $SITES_AVAILABLE"

if [ "$ROUTING" = "files" ]; then
    LOCATION_BODY='try_files $uri $uri.html $uri/ =404;'
    ERROR_PAGE='error_page 404 /404.html;'
else
    LOCATION_BODY='try_files $uri $uri/ /index.html;'
    ERROR_PAGE=''
fi

sudo tee "$SITES_AVAILABLE" > /dev/null <<EOF
# $NAME - sitio estático (puerto $PORT, rutas: $ROUTING)
# Generado por: $CMDLET -Apply (macss-devops)
server {
    listen $PORT;
    server_name _;

    root $WEB_ROOT;
    index index.html index.htm;
    $ERROR_PAGE

    location / {
        $LOCATION_BODY
    }
}
EOF

# ─── 3. Crear symlink en sites-enabled ──────────────────
if [ ! -L "$SITES_ENABLED" ]; then
    echo "Creando symlink en sites-enabled..."
    sudo ln -s "$SITES_AVAILABLE" "$SITES_ENABLED"
else
    echo "Symlink ya existe en sites-enabled."
fi

# ─── 4. Validar configuración ───────────────────────────
echo "Validando configuración nginx..."
if ! sudo nginx -t 2>&1; then
    echo "ERROR: Configuración nginx inválida. Eliminando config creada..." >&2
    sudo rm -f "$SITES_AVAILABLE" "$SITES_ENABLED"
    exit 1
fi

# ─── 5. Recargar nginx ──────────────────────────────────
echo "Recargando nginx..."
sudo systemctl reload nginx

echo "Nginx configurado: puerto $PORT -> $WEB_ROOT"
echo "NGINX:CREATED"
