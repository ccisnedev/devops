#!/bin/bash
# Switch-Release.sh
# Mueve 'current' de una app a un release que ya está en el servidor (ADR 0026): el rollback y
# su vuelta automática. No sube, extrae ni reinicia nada. Va precedido de Release-Lib.sh y del
# chequeo del tipo de app (ReleaseCheck-<tipo>.sh), que define macss_release_check.
#
# Todo se valida ANTES de tocar 'current': si algo falla, 'current' queda como estaba.
#
# Códigos de salida:
#   0  'current' movido y registrado
#   1  la app no tiene un 'current' que sea symlink
#   3  'current' ya no es el que vio el plan (otra operación lo cambió): repetir -Plan
#   4  el release destino no existe, está incompleto o ya no es como lo vio el plan (lo que
#      exige el chequeo del tipo de app: el PORT de una API, por ejemplo)
#   75 otra operación está en curso (bloqueo)
#
# Con cualquier código distinto de 0 (también el 75 del bloqueo, un 1 por falta de flock o un
# fallo de set -e) la última línea es CURRENT:<estado>, lo que es 'current' al salir, leído sin el
# bloqueo (macss_current_state): para que el mensaje final diga en qué estado quedó y no repita
# lo que vio el plan ni lo suponga.
#   CURRENT:<release>    el release al que apunta
#   CURRENT:notlink      existe y no es un symlink
#   CURRENT:none         no existe
#   CURRENT:unreadable   no se pudo leer (la carpeta de la app no existe o no se puede leer)
#
# Variables reemplazadas por PowerShell:
#   __APP_DIR__          : carpeta de la app (ej: /var/www/<name> o /opt/app/<name>)
#   __TARGET__           : release destino
#   __EXPECTED_CURRENT__ : release que el plan vio en 'current'
#   __ACTION__           : rollback | revert (queda en el historial)
#   __ACTOR__            : usuario@equipo de quien ejecuta el cmdlet
#   __USE_SUDO__         : (opcional) "1" si la carpeta de la app no es del usuario de despliegue
#                          (runtime.useSudo de las APIs); sin reemplazar, "0"

set -e

APP_DIR="__APP_DIR__"
TARGET="__TARGET__"
EXPECTED_CURRENT="__EXPECTED_CURRENT__"
ACTION="__ACTION__"
ACTOR="__ACTOR__"
USE_SUDO="__USE_SUDO__"
case "$USE_SUDO" in __*__) USE_SUDO="0";; esac
if [ "$USE_SUDO" = "1" ]; then SUDO="sudo"; LOCK_MODE="sudo"; else SUDO=""; LOCK_MODE=""; fi

CURRENT_LINK="$APP_DIR/current"
TARGET_DIR="$APP_DIR/releases/$TARGET"

trap 'rc=$?; [ "$rc" -eq 0 ] || echo "CURRENT:$(macss_current_state "$APP_DIR")"; exit "$rc"' EXIT

macss_lock "$APP_DIR" $LOCK_MODE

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
macss_release_check "$TARGET_DIR" "$TARGET"
if [ -n "$RC_PROBLEM" ]; then
    echo "ERROR: el release $TARGET no se puede activar: $RC_PROBLEM." >&2
    exit 4
fi

# Un solo rename(2), como en el despliegue: no hay instante sin 'current'.
$SUDO ln -sfn "$TARGET_DIR" "$CURRENT_LINK.tmp-$$"
$SUDO mv -T "$CURRENT_LINK.tmp-$$" "$CURRENT_LINK"
echo "Symlink 'current' -> releases/$TARGET (antes: $CUR)"

macss_history_append "$APP_DIR" "$ACTION" "$CUR" "$TARGET" "$ACTOR"
echo "SWITCHED:$CUR>$TARGET"
