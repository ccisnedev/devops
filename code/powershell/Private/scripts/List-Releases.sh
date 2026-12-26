#!/bin/bash
# List-Releases.sh
# Sondeo de solo lectura de los releases de una app desplegada como <app>/releases/<release> +
# <app>/current (ADR 0026): no crea, mueve ni borra nada. Va precedido de Release-Lib.sh y del
# chequeo del tipo de app (ReleaseCheck-<tipo>.sh), que define:
#   macss_release_check <dir> <release>    deja en RC_PROBLEM lo que le falta al release para
#                                          estar completo (vacío si nada), en RC_VERSION su
#                                          versión y en RC_DEPLOYED_AT la fecha que el propio
#                                          release declara (vacía si no declara ninguna)
#   macss_release_details <dir> <release>  (opcional) líneas DETAIL: con lo que el plan del tipo
#                                          de app compara entre releases
#
# Salida, una línea por dato:
#   APPDIR:<ruta>
#   RELEASES:none                      si no existe <app>/releases (nada que listar)
#   CURRENT:<release> | CURRENT:none | CURRENT:notlink
#   PREVIOUS:<release>                 vacío si el historial no lo define
#   HISTORY:<n>                        líneas del historial (0 si no hay)
#   REL:<release>\t<fecha UTC>\t<history|release|mtime>\t<KB>\t<versión>\t<ok|problema>
#   DETAIL:<release>\t<clave>\t<valor> (solo si el tipo de app define macss_release_details)
#
# Variables reemplazadas por PowerShell:
#   __APP_DIR__ : carpeta de la app (ej: /var/www/<name> o /opt/app/<name>)

APP_DIR="__APP_DIR__"
HISTORY="$APP_DIR/.macss/history"

echo "APPDIR:$APP_DIR"
if [ ! -d "$APP_DIR/releases" ]; then
    echo "RELEASES:none"
    exit 0
fi

if [ -L "$APP_DIR/current" ]; then
    echo "CURRENT:$(macss_current_release "$APP_DIR")"
elif [ -e "$APP_DIR/current" ]; then
    echo "CURRENT:notlink"
else
    echo "CURRENT:none"
fi
echo "PREVIOUS:$(macss_history_previous "$APP_DIR")"
if [ -f "$HISTORY" ]; then
    echo "HISTORY:$(wc -l < "$HISTORY" | tr -d ' ')"
else
    echo "HISTORY:0"
fi

# El '/' final deja fuera los archivos; '*' no expande los ocultos (.staging-*).
for d in "$APP_DIR"/releases/*/; do
    [ -d "$d" ] || continue
    d="${d%/}"
    r="$(basename "$d")"

    macss_release_check "$d" "$r"

    # Fecha del último despliegue de ese release según el historial; si no hay, la que declara
    # el propio release y, si tampoco, la de la carpeta.
    ts=""
    if [ -f "$HISTORY" ]; then
        ts="$(awk -F'\t' -v r="$r" '$4 == r && $2 == "deploy" { t = $1 } END { print t }' "$HISTORY")"
    fi
    if [ -n "$ts" ]; then
        src=history
    elif [ -n "$RC_DEPLOYED_AT" ]; then
        ts="$RC_DEPLOYED_AT"
        src=release
    else
        ts="$(date -u -d "@$(stat -c %Y "$d")" +%Y-%m-%dT%H:%M:%SZ)"
        src=mtime
    fi

    kb="$(du -sk "$d" 2>/dev/null | cut -f1)"

    printf 'REL:%s\t%s\t%s\t%s\t%s\t%s\n' "$r" "$ts" "$src" "${kb:-0}" "$RC_VERSION" "${RC_PROBLEM:-ok}"
    if declare -F macss_release_details >/dev/null; then
        macss_release_details "$d" "$r"
    fi
done
