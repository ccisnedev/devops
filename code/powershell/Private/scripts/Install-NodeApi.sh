#!/bin/bash
# Install-NodeApi.sh
# Instala artefactos pre-compilados de un proyecto Node.js/TypeScript
# Extrae tarball (dist/ + node_modules/ + package.json), copia .env, crea symlink
# El build se realiza localmente; este script solo instala los artefactos.
#
# Variables reemplazadas por PowerShell:
#   __NAME__        : nombre del proyecto (de package.json)
#   __VERSION__     : versión (de package.json, ej: 1.2.3)
#   __REMOTE_ROOT__ : directorio base (ej: /opt/app)
#   __NODE_VERSION__: versión mínima requerida (ej: >=18)
#   __USER__        : usuario propietario de los archivos
#   __USE_SUDO__    : "1" usa sudo para las operaciones de archivos; "0" (default) rootless
#   __ENTRYPOINT__  : (ADR 0003, opcional) ruta relativa del entrypoint a validar
#                     (default dist/main.js si no se reemplaza)
#   __RELEASE_ID__  : (ADR 0003, opcional) id de release v{version}+{sha}
#                     (default v$VERSION si no se reemplaza)
#   __GIT_SHA__     : (ADR 0003, opcional) sha corto del commit desplegado (provenance)
#
# Reutilizado por Publish-DartApi (un binario nativo en vez de un script de Node). Para eso hay
# tres placeholders opcionales mas; sin reemplazar el comportamiento es el de Publish-NodeApi:
#   __NODE_VERSION__ = none : no se exige Node.js en el servidor
#   __EXECUTABLE__   = 1    : el entrypoint se marca ejecutable (chmod +x) antes de activar el release
#   __ENV_IN_TARBALL__ = 1  : el .env viaja dentro del tarball (no como archivo aparte en /tmp)
#   __CMDLET__              : cmdlet que se nombra al pedir -PushShared (default Publish-NodeApi)
#
# Va precedido de Release-Lib.sh (Get-ReleaseScript): toma el bloqueo de la app y registra el
# cambio de 'current' en <app>/.macss/history, como Install-StaticWeb.sh (ADR 0026):
#   __ACTOR__       : usuario@equipo de quien ejecuta el cmdlet (default 'desconocido')

set -e

# ─── Cargar nvm si existe ────────────────────────────────
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh" 2>/dev/null || true

NAME="__NAME__"
VERSION="__VERSION__"
REMOTE_ROOT="__REMOTE_ROOT__"
NODE_VERSION_REQ="__NODE_VERSION__"
OWNER="__USER__"
USE_SUDO="__USE_SUDO__"

# sudo is opt-in. Default (rootless): the deploy user owns REMOTE_ROOT/$NAME,
# so no elevation is needed. Set useSudo:true in publish.yaml to deploy into a
# directory the user does not own.
if [ "$USE_SUDO" = "1" ]; then SUDO="sudo"; else SUDO=""; fi

# Placeholders opcionales (ADR 0003 — runtime no-build). Si el caller no los
# reemplaza quedan como tokens __FOO__; el guard generico __*__ aplica un default
# retrocompatible (asi el flujo build:true / dist/main.js no requiere cambios).
ENTRYPOINT="__ENTRYPOINT__"
case "$ENTRYPOINT" in __*__) ENTRYPOINT="dist/main.js";; esac
RELEASE_ID="__RELEASE_ID__"
case "$RELEASE_ID" in __*__) RELEASE_ID="v$VERSION";; esac
GIT_SHA="__GIT_SHA__"
case "$GIT_SHA" in __*__) GIT_SHA="";; esac
EXECUTABLE="__EXECUTABLE__"
case "$EXECUTABLE" in __*__) EXECUTABLE="0";; esac
ENV_IN_TARBALL="__ENV_IN_TARBALL__"
case "$ENV_IN_TARBALL" in __*__) ENV_IN_TARBALL="0";; esac
CMDLET="__CMDLET__"
case "$CMDLET" in __*__) CMDLET="Publish-NodeApi";; esac
ACTOR="__ACTOR__"
case "$ACTOR" in __*__) ACTOR="desconocido";; esac
PROCESS_MANAGER="__PROCESS_MANAGER__"
case "$PROCESS_MANAGER" in __*__) PROCESS_MANAGER="";; esac

APP_DIR="$REMOTE_ROOT/$NAME"
RELEASE_DIR="$APP_DIR/releases/$RELEASE_ID"
CURRENT_LINK="$APP_DIR/current"
TARBALL="/tmp/${NAME}-${RELEASE_ID}.tar.gz"
ENV_FILE="/tmp/${NAME}.env.production"

# ─── 1. Verificar Node.js ───────────────────────────────
if [ "$NODE_VERSION_REQ" = "none" ]; then
    echo "Node.js: no requerido (binario nativo)"
else
    echo "Verificando Node.js..."
    if ! command -v node >/dev/null 2>&1; then
        echo "ERROR: Node.js no está instalado" >&2
        exit 1
    fi

    NODE_CURRENT=$(node -v | sed 's/^v//' | cut -d. -f1)
    NODE_REQUIRED=$(echo "$NODE_VERSION_REQ" | sed 's/[^0-9]//g')

    if [ "$NODE_CURRENT" -lt "$NODE_REQUIRED" ]; then
        echo "ERROR: Node.js v${NODE_CURRENT} instalado, se requiere $NODE_VERSION_REQ" >&2
        exit 1
    fi
    echo "  Node.js v$(node -v | sed 's/^v//') OK"
fi

# Un 'current' que es un directorio (una app instalada a mano) no se pisa: se para antes de
# instalar nada, para no dejar un release que nadie corre.
if [ -e "$CURRENT_LINK" ] && [ ! -L "$CURRENT_LINK" ]; then
    echo "ERROR: $CURRENT_LINK existe y no es un symlink; no se reemplaza." >&2
    exit 1
fi

# Un despliegue y un rollback no mueven 'current' a la vez (ADR 0026). Con sudo, la carpeta
# de la app no es del usuario de despliegue: <app>/.macss se crea con sudo y se le entrega.
if [ "$USE_SUDO" = "1" ]; then macss_lock "$APP_DIR" sudo; else macss_lock "$APP_DIR"; fi

# ─── 2. Crear directorio del release ────────────────────
echo "Creando release directory: $RELEASE_DIR"
$SUDO mkdir -p "$RELEASE_DIR"

# ─── 3. Extraer tarball ─────────────────────────────────
if [ ! -f "$TARBALL" ]; then
    echo "ERROR: Tarball no encontrado: $TARBALL" >&2
    exit 1
fi

echo "Extrayendo tarball (artefactos pre-compilados)..."
$SUDO tar -xzf "$TARBALL" -C "$RELEASE_DIR"
$SUDO rm -f "$TARBALL"

# ─── 4. Copiar .env ─────────────────────────────────────
# Si el .env es un sharedPath, no se sube: vive en shared/ y lo enlaza el paso 4b, igual que
# cualquier otro secreto (issue #79). Avisar de su ausencia convertiria lo normal en
# sospechoso, y el aviso dejaria de leerse justo donde importa.
#
# La lista se desarma igual que en el paso 4b: sin comillas para que se separe en palabras, y
# neutralizando el placeholder sin reemplazar. El 'if' en vez de '&&' porque un '&&' que no se
# cumple en la ultima vuelta deja el bucle en estado 1 y con 'set -e' eso aborta la instalacion.
ENV_SHARED_LIST="__SHARED_PATHS__"
case "$ENV_SHARED_LIST" in __*__) ENV_SHARED_LIST="";; esac
ENV_ES_SHARED=0
for p in $ENV_SHARED_LIST; do
    if [ "$p" = ".env" ]; then ENV_ES_SHARED=1; fi
done

if [ -f "$ENV_FILE" ]; then
    echo "Copiando .env al release..."
    $SUDO cp "$ENV_FILE" "$RELEASE_DIR/.env"
    $SUDO rm -f "$ENV_FILE"
elif [ "$ENV_ES_SHARED" = "1" ]; then
    echo "  .env: sharedPath, se enlaza desde shared/"
elif [ "$ENV_IN_TARBALL" = "1" ] && [ -f "$RELEASE_DIR/.env" ]; then
    # Viene del tarball (Publish-DartApi): contiene secretos, solo para el dueño.
    $SUDO chmod 600 "$RELEASE_DIR/.env"
    echo "  .env: incluido en el tarball del release"
else
    echo "WARNING: No se encontró $ENV_FILE" >&2
fi

# ─── 4a. Copiar ecosystem.config.json generado (ADR 0005: config-as-data pm2) ───
# Publish-NodeApi lo renderiza desde publish.yaml (runtime.env/processes) y lo deja aquí.
# Idempotente: si no se generó (legacy o systemd), este bloque no hace nada.
ECOSYSTEM_STAGED="/tmp/${NAME}.ecosystem.json"
if [ -f "$ECOSYSTEM_STAGED" ]; then
    echo "Copiando ecosystem.config.json generado al release..."
    $SUDO cp "$ECOSYSTEM_STAGED" "$RELEASE_DIR/ecosystem.config.json"
    $SUDO rm -f "$ECOSYSTEM_STAGED"
fi

# ─── 4b. Enlazar shared paths (secretos/archivos runtime gitignoreados, ADR 0003) ───
# Archivos que la app lee en runtime pero que NO estan en git (claves RSA, certs) y
# por tanto no viajan en el tarball. Viven en $REMOTE_ROOT/$NAME/shared/<path> (los
# stagea el operador UNA vez) y se symlinkean dentro de cada release. Falla claro
# (exit 6) si un shared declarado no fue preparado -> evita un crash-loop por ENOENT.
SHARED_PATHS="__SHARED_PATHS__"
case "$SHARED_PATHS" in __*__) SHARED_PATHS="";; esac
if [ -n "$SHARED_PATHS" ]; then
    SHARED_DIR="$REMOTE_ROOT/$NAME/shared"
    for p in $SHARED_PATHS; do
        SRC="$SHARED_DIR/$p"
        # Debe existir Y tener contenido usable: un symlink a algo vacío no fallaría aquí
        # pero dejaría la crypto rota en runtime. Falla claro (exit 6) si el sharedPath:
        #   - no existe
        #   - es un archivo regular vacío (0 bytes)
        #   - es una carpeta sin ningún archivo regular no-vacío
        usable=0
        if [ -f "$SRC" ]; then
            [ -s "$SRC" ] && usable=1
        elif [ -d "$SRC" ]; then
            [ -n "$(find "$SRC" -type f -size +0c -print -quit 2>/dev/null)" ] && usable=1
        fi
        if [ "$usable" -ne 1 ]; then
            echo "ERROR: shared path '$p' (publish.yaml runtime.sharedPaths) falta o está vacío en el servidor:" >&2
            echo "         $SRC" >&2
            echo "       Es un archivo/carpeta runtime NO versionado (secreto/clave) sin contenido usable." >&2
            echo "       Suba su contenido con:  $CMDLET -PushShared" >&2
            exit 6
        fi
        DEST="$RELEASE_DIR/$p"
        $SUDO mkdir -p "$(dirname "$DEST")"
        $SUDO rm -rf "$DEST"
        $SUDO ln -sfn "$SRC" "$DEST"
        echo "  shared enlazado: $p -> $SRC"
    done
fi

# ─── 5. Verificar entrypoint (configurable, ADR 0003) ───
if [ ! -f "$RELEASE_DIR/$ENTRYPOINT" ]; then
    echo "ERROR: entrypoint '$ENTRYPOINT' no encontrado en el release" >&2
    echo "Contenido de $(dirname "$RELEASE_DIR/$ENTRYPOINT"):" >&2
    ls -la "$(dirname "$RELEASE_DIR/$ENTRYPOINT")" 2>&1 || echo "  (directorio no existe)"
    exit 1
fi
echo "  entrypoint OK: $ENTRYPOINT"

# Binario nativo: el tar de Windows/macOS no garantiza el bit de ejecucion.
if [ "$EXECUTABLE" = "1" ]; then
    $SUDO chmod +x "$RELEASE_DIR/$ENTRYPOINT"
    echo "  entrypoint ejecutable (chmod +x)"
fi

# ─── 5b. Provenance: escribir archivo RELEASE ───────────
# Registra que commit corre en este release (anti-drift). En modo sudo el chown -R
# posterior lo incluye; en rootless el deploy user ya es dueno.
printf 'name=%s\nversion=%s\nrelease=%s\nsha=%s\ndeployed_at=%s\n' \
    "$NAME" "$VERSION" "$RELEASE_ID" "$GIT_SHA" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    | $SUDO tee "$RELEASE_DIR/RELEASE" >/dev/null
echo "  RELEASE escrito (sha=${GIT_SHA:-none})"

# ─── 6. Ajustar permisos (solo en modo sudo; en rootless el deploy user ya es dueño) ───
if [ "$USE_SUDO" = "1" ]; then
    sudo chown -R "$OWNER":"$OWNER" "$RELEASE_DIR"
fi
# ─── 6a. El .env que bash va a cargar (#151) ────────────
# Con pm2 y sin ecosystem en el release, Manage-NodeProcess.sh carga el .env con
# 'set -a; . .env'. Si bash no puede (un shared/.env que no pasó por la revisión local de
# -Apply), se detiene aquí, antes de mover 'current': la app sigue con el release que corre.
# Va después del chown para leerlo con los mismos permisos que Manage-NodeProcess.sh. El
# mensaje de bash no se muestra: puede citar parte de un valor. __PROCESS_MANAGER__ (pm2 |
# systemd) sin reemplazar: no se revisa.
if [ "$PROCESS_MANAGER" = "pm2" ] && [ -f "$RELEASE_DIR/.env" ] \
    && [ ! -f "$RELEASE_DIR/ecosystem.config.json" ] && [ ! -f "$RELEASE_DIR/ecosystem.config.cjs" ] \
    && [ ! -f "$RELEASE_DIR/ecosystem.config.js" ]; then
    set +e
    ENV_LOAD_ERR="$( (set -e; set -a; . "$RELEASE_DIR/.env") 2>&1 >/dev/null )"
    ENV_LOAD_RC=$?
    set -e
    if [ "$ENV_LOAD_RC" -ne 0 ]; then
        ENV_BAD_LINE="$(printf '%s\n' "$ENV_LOAD_ERR" | sed -nE 's/.*: line ([0-9]+): .*/\1/p' | head -n 1)"
        ENV_BAD_KEY=""
        if [ -n "$ENV_BAD_LINE" ]; then
            ENV_BAD_KEY="$(sed -n "${ENV_BAD_LINE}p" "$RELEASE_DIR/.env" | sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/p')"
        fi
        echo "ERROR: bash no puede cargar el .env del release como asignaciones CLAVE=valor (código $ENV_LOAD_RC)." >&2
        if [ -n "$ENV_BAD_LINE" ]; then echo "  Cerca de la línea $ENV_BAD_LINE${ENV_BAD_KEY:+ ($ENV_BAD_KEY)}." >&2; fi
        echo "  Ponga entre comillas simples los valores con espacios o caracteres de shell: CLAVE='valor con espacios'." >&2
        echo "  No se movió 'current': la app sigue con el release que corre; $RELEASE_ID quedó sin activar." >&2
        exit 9
    fi
fi

# ─── 7. Mover 'current' de forma atómica ────────────────
# 'ln -sfn' borra y crea: entre los dos pasos no hay 'current'. Crear el enlace con otro
# nombre y renombrarlo encima (mv -T) es un solo rename(2).
PREV="$(macss_current_release "$APP_DIR")"
if [ -n "$PREV" ]; then
    echo "Release anterior: $PREV"
fi
$SUDO ln -sfn "$RELEASE_DIR" "$CURRENT_LINK.tmp-$$"
$SUDO mv -T "$CURRENT_LINK.tmp-$$" "$CURRENT_LINK"

echo "Symlink 'current' -> releases/$RELEASE_ID"
macss_history_append "$APP_DIR" deploy "$PREV" "$RELEASE_ID" "$ACTOR"
echo "DEPLOYED:$RELEASE_ID"
