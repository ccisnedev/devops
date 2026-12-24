#!/bin/bash
# ReleaseCheck-NodeApi.sh
# Qué hace completo un release de Publish-NodeApi y qué compara su plan de rollback (ADR 0026,
# ADR 0027). PowerShell lo antepone, después de Release-Lib.sh, a List-Releases.sh y
# Switch-Release.sh: no se ejecuta solo.
#
# Completo = el archivo RELEASE que escribe Install-NodeApi.sh declara ese release, y está el
# entrypoint de publish.yaml.
#
# Variables reemplazadas por PowerShell:
#   __ENTRYPOINT__ : runtime.entrypoint de publish.yaml (ej: dist/main.js), relativo al release

MACSS_ENTRYPOINT="__ENTRYPOINT__"

# macss_release_check <dir> <release>: RC_PROBLEM (vacío si está completo), RC_VERSION y
# RC_DEPLOYED_AT (los dos del archivo RELEASE).
macss_release_check() {
    local d="$1" r="$2"
    RC_PROBLEM=""
    RC_VERSION=""
    RC_DEPLOYED_AT=""
    if [ -f "$d/RELEASE" ]; then
        RC_VERSION="$(sed -n 's/^version=//p' "$d/RELEASE" | head -n 1)"
        RC_DEPLOYED_AT="$(sed -n 's/^deployed_at=//p' "$d/RELEASE" | head -n 1)"
        if ! grep -qxF "release=$r" "$d/RELEASE"; then
            RC_PROBLEM="RELEASE no declara $r"
        fi
    else
        RC_PROBLEM="falta RELEASE"
    fi
    if [ ! -f "$d/$MACSS_ENTRYPOINT" ]; then
        RC_PROBLEM="${RC_PROBLEM:+$RC_PROBLEM, }falta $MACSS_ENTRYPOINT"
    fi
    return 0
}

# macss_release_details <dir> <release>: lo que el plan del rollback compara entre el release
# activo y el destino.
#   env        file (el release trae su .env) | shared (enlace a shared/.env) | none
#   envkeys    los NOMBRES de las claves del .env, separados por comas. Nunca los valores: el
#              sed los corta aquí, en el servidor, como el sondeo del contrato (issue #79)
#   port       el valor de PORT, la única excepción declarada: el healthcheck lo necesita y
#              no es un secreto
#   ecosystem  el ecosystem de pm2 que trae el release (el generado o uno escrito a mano)
macss_release_details() {
    local d="$1" r="$2" env="$1/.env" mode keys port f
    if [ -L "$env" ]; then
        mode=shared
    elif [ -f "$env" ]; then
        mode=file
    else
        mode=none
    fi
    printf 'DETAIL:%s\tenv\t%s\n' "$r" "$mode"
    if [ -r "$env" ]; then
        keys="$(tr -d '\r' < "$env" | sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=.*/\2/p' | sort -u | tr '\n' ',')"
        port="$(tr -d '\r' < "$env" | sed -nE "s/^[[:space:]]*(export[[:space:]]+)?PORT[[:space:]]*=[[:space:]]*[\"']?([0-9]+)[\"']?[[:space:]]*\$/\2/p" | tail -n 1)"
        printf 'DETAIL:%s\tenvkeys\t%s\n' "$r" "${keys%,}"
        printf 'DETAIL:%s\tport\t%s\n' "$r" "$port"
    fi
    # El mismo orden en que lo busca Manage-NodeProcess.sh: el primero que exista es el que usa pm2.
    for f in ecosystem.config.json ecosystem.config.cjs ecosystem.config.js; do
        if [ -f "$d/$f" ]; then
            printf 'DETAIL:%s\tecosystem\t%s\n' "$r" "$f"
            break
        fi
    done
    return 0
}
