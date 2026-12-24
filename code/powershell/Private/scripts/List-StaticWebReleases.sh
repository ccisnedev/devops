#!/bin/bash
# List-StaticWebReleases.sh
# Sondeo de solo lectura de los releases de un sitio estático (ADR 0026): no crea, mueve ni
# borra nada. Va precedido de Release-Lib.sh.
#
# Salida, una línea por dato:
#   APPDIR:<ruta>
#   RELEASES:none                      si no existe <app>/releases (nada que listar)
#   CURRENT:<release> | CURRENT:none | CURRENT:notlink
#   PREVIOUS:<release>                 vacío si el historial no lo define
#   HISTORY:<n>                        líneas del historial (0 si no hay)
#   REL:<release>\t<fecha UTC>\t<history|mtime>\t<KB>\t<versión>\t<ok|problema>
#
# Variables reemplazadas por PowerShell:
#   __NAME__     : nombre de despliegue
#   __WEB_ROOT__ : directorio base web (ej: /var/www)
#   __MANIFEST__ : archivo que el módulo escribe en el sitio para declarar el release

NAME="__NAME__"
WEB_ROOT="__WEB_ROOT__"
MANIFEST="__MANIFEST__"

APP_DIR="$WEB_ROOT/$NAME"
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
    r="$(basename "$d")"

    # Fecha del último despliegue de ese release según el historial; si no hay, la de la carpeta.
    ts=""
    if [ -f "$HISTORY" ]; then
        ts="$(awk -F'\t' -v r="$r" '$4 == r && $2 == "deploy" { t = $1 } END { print t }' "$HISTORY")"
    fi
    if [ -n "$ts" ]; then
        src=history
    else
        ts="$(date -u -d "@$(stat -c %Y "$d")" +%Y-%m-%dT%H:%M:%SZ)"
        src=mtime
    fi

    kb="$(du -sk "$d" 2>/dev/null | cut -f1)"

    ver=""
    problem=""
    for f in index.html "$MANIFEST"; do
        [ -f "$d/$f" ] || problem="${problem:+$problem, }falta $f"
    done
    if [ -f "$d/$MANIFEST" ]; then
        ver="$(grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$d/$MANIFEST" | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/')"
        if ! grep -q "\"release\"[[:space:]]*:[[:space:]]*\"$r\"" "$d/$MANIFEST"; then
            problem="${problem:+$problem, }$MANIFEST no declara $r"
        fi
    fi

    printf 'REL:%s\t%s\t%s\t%s\t%s\t%s\n' "$r" "$ts" "$src" "${kb:-0}" "$ver" "${problem:-ok}"
done
