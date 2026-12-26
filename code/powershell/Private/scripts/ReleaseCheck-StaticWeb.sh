#!/bin/bash
# ReleaseCheck-StaticWeb.sh
# Qué hace completo un release de Publish-StaticWeb (ADR 0026). PowerShell lo antepone, después
# de Release-Lib.sh, a List-Releases.sh y Switch-Release.sh: no se ejecuta solo.
#
# Completo = index.html y el manifiesto que el módulo escribe en el sitio, declarando ese release.
#
# Variables reemplazadas por PowerShell:
#   __MANIFEST__ : archivo que el módulo escribe en el sitio para declarar el release

MACSS_MANIFEST="__MANIFEST__"

# macss_release_check <dir> <release>: RC_PROBLEM (vacío si está completo), RC_VERSION y
# RC_DEPLOYED_AT (el sitio no declara su fecha de despliegue: siempre vacía).
macss_release_check() {
    local d="$1" r="$2" f
    RC_PROBLEM=""
    RC_VERSION=""
    RC_DEPLOYED_AT=""
    for f in index.html "$MACSS_MANIFEST"; do
        [ -f "$d/$f" ] || RC_PROBLEM="${RC_PROBLEM:+$RC_PROBLEM, }falta $f"
    done
    if [ -f "$d/$MACSS_MANIFEST" ]; then
        RC_VERSION="$(grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$d/$MACSS_MANIFEST" | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/')"
        if ! grep -q "\"release\"[[:space:]]*:[[:space:]]*\"$r\"" "$d/$MACSS_MANIFEST"; then
            RC_PROBLEM="${RC_PROBLEM:+$RC_PROBLEM, }$MACSS_MANIFEST no declara $r"
        fi
    fi
    return 0
}
