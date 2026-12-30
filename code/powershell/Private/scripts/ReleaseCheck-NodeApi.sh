#!/bin/bash
# ReleaseCheck-NodeApi.sh
# Qué hace completo un release de Publish-NodeApi y qué compara su plan de rollback (ADR 0026,
# ADR 0027). PowerShell lo antepone, después de Release-Lib.sh, a List-Releases.sh y
# Switch-Release.sh: no se ejecuta solo.
#
# Completo = el archivo RELEASE que escribe Install-NodeApi.sh declara ese release, y está el
# entrypoint de publish.yaml. En el cambio de un rollback, además, su .env declara el PORT con
# el que el plan va a verificarlo: el servidor no mueve 'current' a un release que el plan no
# vio así (ADR 0027 §4).
#
# Variables reemplazadas por PowerShell:
#   __ENTRYPOINT__    : runtime.entrypoint de publish.yaml (ej: dist/main.js), relativo al release
#   __EXPECTED_PORT__ : (solo en el cambio de un rollback) el PORT del destino que vio el plan;
#                       sin reemplazar, no se exige

MACSS_ENTRYPOINT="__ENTRYPOINT__"
MACSS_EXPECTED_PORT="__EXPECTED_PORT__"
case "$MACSS_EXPECTED_PORT" in __*__) MACSS_EXPECTED_PORT="";; esac

# macss_release_port <dir>: el valor de PORT en el .env del release (se sigue el enlace, si lo
# es); vacío si no lo declara o no se puede leer.
macss_release_port() {
    [ -r "$1/.env" ] || return 0
    tr -d '\r' < "$1/.env" | sed -nE "s/^[[:space:]]*(export[[:space:]]+)?PORT[[:space:]]*=[[:space:]]*[\"']?([0-9]+)[\"']?[[:space:]]*\$/\2/p" | tail -n 1
}

# macss_release_check <dir> <release>: RC_PROBLEM (vacío si está completo), RC_VERSION y
# RC_DEPLOYED_AT (los dos del archivo RELEASE).
macss_release_check() {
    local d="$1" r="$2" port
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
    if [ -n "$MACSS_EXPECTED_PORT" ]; then
        port="$(macss_release_port "$d")"
        if [ -z "$port" ]; then
            RC_PROBLEM="${RC_PROBLEM:+$RC_PROBLEM, }su .env no declara PORT"
        elif [ "$port" != "$MACSS_EXPECTED_PORT" ]; then
            RC_PROBLEM="${RC_PROBLEM:+$RC_PROBLEM, }su PORT es $port y el plan vio $MACSS_EXPECTED_PORT"
        fi
    fi
    return 0
}

# macss_release_env_source <dir>: de dónde sale el .env del release, en RC_ENV_SOURCE:
#   file      un archivo, o un enlace a un archivo del propio release
#   shared    un enlace que resuelve dentro de shared/ de la app
#   external  un enlace a otro sitio; RC_ENV_LINK es la ruta a la que resuelve
#   none      no hay .env
macss_release_env_source() {
    local d="$1" env="$1/.env" rd sd
    RC_ENV_SOURCE=none
    RC_ENV_LINK=""
    if [ ! -L "$env" ]; then
        if [ -f "$env" ]; then RC_ENV_SOURCE=file; fi
        return 0
    fi
    # La carpeta de la app es la que contiene releases/.
    rd="$(readlink -f "$d")"
    sd="$(readlink -f "${d%/releases/*}/shared")"
    RC_ENV_LINK="$(readlink -f "$env" 2>/dev/null || readlink "$env")"
    case "$RC_ENV_LINK" in
        "$sd"/*) RC_ENV_SOURCE=shared ;;
        "$rd"/*) RC_ENV_SOURCE=file ;;
        *) RC_ENV_SOURCE=external ;;
    esac
    return 0
}

# macss_release_details <dir> <release>: lo que el plan del rollback compara entre el release
# activo y el destino.
#   env        file | shared | external | none: ver macss_release_env_source
#   envlink    (solo external) la ruta a la que resuelve el enlace
#   envkeys    los NOMBRES de las claves del .env, separados por comas. Nunca los valores: el
#              sed los corta aquí, en el servidor, como el sondeo del contrato (issue #79)
#   port       el valor de PORT, la única excepción declarada: el healthcheck lo necesita y
#              no es un secreto
#   ecosystem  el ecosystem de pm2 que trae el release (el generado o uno escrito a mano)
#   node_major el major de Node con que se compilaron sus módulos nativos (node_major= de su
#              RELEASE, ADR 0031); no se imprime si el release no lo registra
macss_release_details() {
    local d="$1" r="$2" env="$1/.env" keys f
    macss_release_env_source "$d"
    printf 'DETAIL:%s\tenv\t%s\n' "$r" "$RC_ENV_SOURCE"
    if [ "$RC_ENV_SOURCE" = "external" ]; then
        printf 'DETAIL:%s\tenvlink\t%s\n' "$r" "$RC_ENV_LINK"
    fi
    if [ -r "$env" ]; then
        keys="$(tr -d '\r' < "$env" | sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=.*/\2/p' | sort -u | tr '\n' ',')"
        printf 'DETAIL:%s\tenvkeys\t%s\n' "$r" "${keys%,}"
        printf 'DETAIL:%s\tport\t%s\n' "$r" "$(macss_release_port "$d")"
    fi
    # El mismo orden en que lo busca Manage-NodeProcess.sh: el primero que exista es el que usa pm2.
    for f in ecosystem.config.json ecosystem.config.cjs ecosystem.config.js; do
        if [ -f "$d/$f" ]; then
            printf 'DETAIL:%s\tecosystem\t%s\n' "$r" "$f"
            break
        fi
    done
    if [ -r "$d/RELEASE" ]; then
        keys="$(sed -nE 's/^node_major=([0-9]+)[[:space:]]*$/\1/p' "$d/RELEASE" | head -n 1)"
        if [ -n "$keys" ]; then printf 'DETAIL:%s\tnode_major\t%s\n' "$r" "$keys"; fi
    fi
    return 0
}
