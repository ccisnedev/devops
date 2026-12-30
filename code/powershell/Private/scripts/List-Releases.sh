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
#   REL:<release>\t<fecha UTC>\t<history|release|mtime>\t<KB>\t<versión>\t<ok|problema>\t<último uso>
#       último uso: la última vez que el release pasó a ser 'current' según el historial
#       (deploy, rollback o revert), vacío si el historial no lo registra. La retención ordena
#       por ella (ADR 0033): un release al que se volvió con -RollbackTo es reciente.
#   DETAIL:<release>\t<clave>\t<valor> (solo si el tipo de app define macss_release_details)
#   STALE:<carpeta>\t<KB>\t<alive|dead> una carpeta releases/.prune-<release>-<pid>-<arranque>
#                                      que dejó un borrado de la retención (registrada en
#                                      prune.log): alive si ese borrado sigue corriendo
#   CURRENTPATH:ok | CURRENTPATH:bad\t<ruta> (solo con __USAGE__=1) si 'current' apunta
#                                      exactamente a releases/<release>; si no, adónde llega
#   LINKREL:<release>                  (solo con __USAGE__=1) una entrada de releases/ que es un
#                                      symlink, no una carpeta del módulo
#   INUSE:<release>\t<qué>            (solo con __USAGE__=1) lo que usa ese release: un proceso,
#                                      pm2 o la unidad de systemd (macss_releases_in_use)
#   USAGE:ok | USAGE:unknown\t<por qué> (solo con __USAGE__=1) la última línea: si se pudo
#                                      saber qué releases están en uso
#
# Variables reemplazadas por PowerShell:
#   __APP_DIR__ : carpeta de la app (ej: /var/www/<name> o /opt/app/<name>)
#   __USAGE__   : (opcional) "1" para sondear también qué releases están en uso (la retención y
#                 -ShowReleases con releases.keep); sin reemplazar, no se sondea
#   __UNIT__    : (opcional) la unidad de systemd de la app, para el sondeo de uso

APP_DIR="__APP_DIR__"
HISTORY="$APP_DIR/.macss/history"
MACSS_USAGE="__USAGE__"
case "$MACSS_USAGE" in __*__) MACSS_USAGE="0";; esac
MACSS_UNIT="__UNIT__"
case "$MACSS_UNIT" in __*__) MACSS_UNIT="";; esac

echo "APPDIR:$APP_DIR"
if [ ! -d "$APP_DIR/releases" ]; then
    echo "RELEASES:none"
    exit 0
fi

# Con <app>/releases legible, la carpeta de la app también lo es: nunca unreadable.
echo "CURRENT:$(macss_current_state "$APP_DIR")"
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
    # el propio release y, si tampoco, la de la carpeta. Y la última vez que fue 'current'.
    ts=""
    act=""
    if [ -f "$HISTORY" ]; then
        IFS='|' read -r ts act < <(awk -F'\t' -v r="$r" '
            $4 == r && $2 == "deploy" { t = $1 }
            $4 == r && ($2 == "deploy" || $2 == "rollback" || $2 == "revert") { a = $1 }
            END { print t "|" a }' "$HISTORY")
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

    printf 'REL:%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$r" "$ts" "$src" "${kb:-0}" "$RC_VERSION" "${RC_PROBLEM:-ok}" "$act"
    if declare -F macss_release_details >/dev/null; then
        macss_release_details "$d" "$r"
    fi
done

macss_stale_prunes "$APP_DIR"

if [ "$MACSS_USAGE" = "1" ]; then
    if [ -L "$APP_DIR/current" ]; then
        if macss_current_exact "$APP_DIR"; then
            echo "CURRENTPATH:ok"
        else
            printf 'CURRENTPATH:bad\t%s\n' "$(readlink -f "$APP_DIR/current" 2>/dev/null)"
        fi
    fi
    for d in "$APP_DIR"/releases/*; do
        if [ -L "$d" ]; then printf 'LINKREL:%s\n' "${d##*/}"; fi
    done
    macss_releases_in_use "$APP_DIR" "$MACSS_UNIT"
fi
