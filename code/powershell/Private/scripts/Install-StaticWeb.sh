#!/bin/bash
# Install-StaticWeb.sh
# Instala un sitio estático ya compilado: extrae el tar.gz en un directorio temporal, lo
# verifica, lo deja como releases/<release> y mueve el symlink 'current' de forma atómica.
# El build se hace en local; este script solo instala. Va precedido de Release-Lib.sh: toma el
# bloqueo de la app y registra el cambio de 'current' en el historial (ADR 0026).
#
# No usa sudo (ADR 0023 §7): corre como el usuario de despliegue, que debe ser dueño de
# <webroot>/<name>. Crear esa carpeta es una preparación única que hace un administrador; si
# falta, el script se detiene y dice el comando. nginx solo necesita LEER: los archivos quedan
# del usuario de despliegue con 644/755, no de www-data.
#
# Variables reemplazadas por PowerShell:
#   __NAME__     : nombre de despliegue (publish.yaml 'name', o el del package.json/pubspec)
#   __RELEASE__  : identificador del release (v1.2.3+abc1234)
#   __WEB_ROOT__ : directorio base web (ej: /var/www)
#   __ARCHIVE__  : ruta del tar.gz subido (ej: /tmp/<name>_web_<release>.tar.gz)
#   __MANIFEST__ : archivo que el módulo escribe en el sitio para declarar lo servido
#   __ACTOR__    : usuario@equipo de quien ejecuta el cmdlet (queda en el historial)

set -e

NAME="__NAME__"
RELEASE="__RELEASE__"
WEB_ROOT="__WEB_ROOT__"
ARCHIVE="__ARCHIVE__"
MANIFEST="__MANIFEST__"
ACTOR="__ACTOR__"

APP_DIR="$WEB_ROOT/$NAME"
RELEASE_DIR="$APP_DIR/releases/$RELEASE"
CURRENT_LINK="$APP_DIR/current"
STAGING_DIR="$APP_DIR/releases/.staging-$$"

DEPLOY_USER="$(id -un)"
DEPLOY_GROUP="$(id -gn)"

cleanup() { rm -rf "$STAGING_DIR"; rm -f "$ARCHIVE"; }
trap cleanup EXIT

# ─── 1. Verificar el archivo subido ─────────────────────
if [ ! -f "$ARCHIVE" ]; then
    echo "ERROR: archivo no encontrado: $ARCHIVE" >&2
    exit 1
fi

# Un 'current' que es un directorio (un sitio publicado a mano) no se pisa: se para antes de
# instalar nada, para no dejar una release que nadie sirve.
if [ -e "$CURRENT_LINK" ] && [ ! -L "$CURRENT_LINK" ]; then
    echo "ERROR: $CURRENT_LINK existe y no es un symlink; no se reemplaza." >&2
    exit 1
fi

# La carpeta del sitio debe ser del usuario de despliegue (preparación única).
if [ ! -d "$APP_DIR" ] && ! mkdir "$APP_DIR" 2>/dev/null; then
    echo "ERROR: $APP_DIR no existe y $DEPLOY_USER no puede crearlo." >&2
    echo "Preparación única (un administrador): sudo install -d -o \"$DEPLOY_USER\" -g \"$DEPLOY_GROUP\" -m 755 $APP_DIR" >&2
    exit 1
fi
if [ ! -w "$APP_DIR" ] || { [ -d "$APP_DIR/releases" ] && [ ! -w "$APP_DIR/releases" ]; }; then
    echo "ERROR: $APP_DIR no es escribible por $DEPLOY_USER." >&2
    echo "Preparación única (un administrador): sudo chown -R \"$DEPLOY_USER:$DEPLOY_GROUP\" $APP_DIR" >&2
    exit 1
fi

# Un despliegue y un rollback no mueven 'current' a la vez (ADR 0026).
macss_lock "$APP_DIR"

# ─── 2. Extraer en un directorio temporal ───────────────
# Se extrae aparte y se verifica antes de tocar releases/<release>: un tar truncado no debe
# dejar a medias una release que quizá es la que está sirviendo 'current'.
mkdir -p "$APP_DIR/releases"
mkdir -p "$STAGING_DIR"
echo "Extrayendo artefactos..."
tar -xzf "$ARCHIVE" -C "$STAGING_DIR" --no-same-owner

# ─── 3. Verificar el contenido ──────────────────────────
for f in index.html "$MANIFEST"; do
    if [ ! -f "$STAGING_DIR/$f" ]; then
        echo "ERROR: falta $f en el artefacto" >&2
        ls -la "$STAGING_DIR" >&2 || true
        exit 1
    fi
done
if ! grep -q "\"release\"[[:space:]]*:[[:space:]]*\"$RELEASE\"" "$STAGING_DIR/$MANIFEST"; then
    echo "ERROR: $MANIFEST no declara el release $RELEASE" >&2
    exit 1
fi
echo "  index.html y $MANIFEST OK"

# ─── 4. Permisos: nginx lee, solo el usuario de despliegue escribe ─
find "$STAGING_DIR" -type d -exec chmod 755 {} +
find "$STAGING_DIR" -type f -exec chmod 644 {} +

# ─── 5. Dejar la release en su sitio ────────────────────
if [ -d "$RELEASE_DIR" ]; then
    echo "Release $RELEASE ya existe: se reemplaza."
    rm -rf "$RELEASE_DIR"
fi
mv "$STAGING_DIR" "$RELEASE_DIR"

# ─── 6. Mover 'current' de forma atómica ────────────────
# 'ln -sfn' borra y crea: entre los dos pasos no hay 'current'. Crear el enlace con otro
# nombre y renombrarlo encima (mv -T) es un solo rename(2).
PREV="$(macss_current_release "$APP_DIR")"
if [ -n "$PREV" ]; then
    echo "Release anterior: $PREV"
fi
ln -sfn "$RELEASE_DIR" "$CURRENT_LINK.tmp-$$"
mv -T "$CURRENT_LINK.tmp-$$" "$CURRENT_LINK"

echo "Symlink 'current' -> releases/$RELEASE"
macss_history_append "$APP_DIR" deploy "$PREV" "$RELEASE" "$ACTOR"
echo "DEPLOYED:$RELEASE"
