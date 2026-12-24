#!/bin/bash
# Switch-StaticWebRelease.sh
# Mueve 'current' de un sitio estático a un release que ya está en el servidor (ADR 0026): el
# rollback y su vuelta automática. No sube ni extrae nada. Va precedido de Release-Lib.sh.
#
# Todo se valida ANTES de tocar 'current': si algo falla, 'current' queda como estaba.
#
# Códigos de salida:
#   0  'current' movido y registrado
#   1  el sitio no tiene un 'current' que sea symlink
#   3  'current' ya no es el que vio el plan (otra operación lo cambió): repetir -Plan
#   4  el release destino no existe o está incompleto
#   75 otra operación está en curso (bloqueo)
#
# Variables reemplazadas por PowerShell:
#   __NAME__             : nombre de despliegue
#   __WEB_ROOT__         : directorio base web (ej: /var/www)
#   __MANIFEST__         : archivo que el módulo escribe en el sitio para declarar el release
#   __TARGET__           : release destino
#   __EXPECTED_CURRENT__ : release que el plan vio en 'current'
#   __ACTION__           : rollback | revert (queda en el historial)
#   __ACTOR__            : usuario@equipo de quien ejecuta el cmdlet

set -e

NAME="__NAME__"
WEB_ROOT="__WEB_ROOT__"
MANIFEST="__MANIFEST__"
TARGET="__TARGET__"
EXPECTED_CURRENT="__EXPECTED_CURRENT__"
ACTION="__ACTION__"
ACTOR="__ACTOR__"

APP_DIR="$WEB_ROOT/$NAME"
CURRENT_LINK="$APP_DIR/current"
TARGET_DIR="$APP_DIR/releases/$TARGET"

macss_lock "$APP_DIR"

if [ ! -L "$CURRENT_LINK" ]; then
    echo "ERROR: $CURRENT_LINK no es un symlink; no hay un release activo del que volver." >&2
    exit 1
fi

CUR="$(macss_current_release "$APP_DIR")"
if [ "$CUR" != "$EXPECTED_CURRENT" ]; then
    echo "ERROR: 'current' cambió desde el plan: ahora es $CUR (el plan vio $EXPECTED_CURRENT). Repita -Plan." >&2
    exit 3
fi

if [ ! -d "$TARGET_DIR" ]; then
    echo "ERROR: el release $TARGET no existe en $APP_DIR/releases." >&2
    exit 4
fi
for f in index.html "$MANIFEST"; do
    if [ ! -f "$TARGET_DIR/$f" ]; then
        echo "ERROR: el release $TARGET está incompleto: falta $f." >&2
        exit 4
    fi
done
if ! grep -q "\"release\"[[:space:]]*:[[:space:]]*\"$TARGET\"" "$TARGET_DIR/$MANIFEST"; then
    echo "ERROR: $MANIFEST de $TARGET no declara ese release." >&2
    exit 4
fi

# Un solo rename(2), como en el despliegue: no hay instante sin 'current'.
ln -sfn "$TARGET_DIR" "$CURRENT_LINK.tmp-$$"
mv -T "$CURRENT_LINK.tmp-$$" "$CURRENT_LINK"
echo "Symlink 'current' -> releases/$TARGET (antes: $CUR)"

macss_history_append "$APP_DIR" "$ACTION" "$CUR" "$TARGET" "$ACTOR"
echo "SWITCHED:$CUR>$TARGET"
