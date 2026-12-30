#!/bin/bash
# Manage-NodeProcess.sh
# Gestiona el proceso Node.js con systemd o PM2
#
# Variables reemplazadas por PowerShell:
#   __NAME__             : nombre del proyecto
#   __PROCESS_MANAGER__  : systemd | pm2
#   __ENTRY_PATH__       : ruta absoluta al entrypoint (ej: /opt/app/myapi/current/dist/main.js)
#   __WORKING_DIR__      : directorio de trabajo (ej: /opt/app/myapi/current)
#   __ENV_FILE__         : ruta absoluta al .env (ej: /opt/app/myapi/current/.env)
#   __PORT__             : puerto de la aplicación
#   __USER__             : usuario que ejecuta el proceso
#   __INTERPRETER__      : (opcional) 'none' = el entrypoint es un binario nativo ejecutable (p. ej.
#                          Publish-DartApi): pm2 arranca con '--interpreter none' (o 'interpreter: none'
#                          en el ecosystem) y systemd ejecuta el binario sin 'node'. Sin reemplazar,
#                          el entrypoint es un script de Node (comportamiento de Publish-NodeApi).

set -e

# ─── Cargar nvm si existe ────────────────────────────────
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh" 2>/dev/null || true

# Obtener ruta absoluta a node (para systemd unit file)
NODE_BIN=$(command -v node 2>/dev/null || echo "/usr/bin/node")

NAME="__NAME__"
PROCESS_MANAGER="__PROCESS_MANAGER__"
ENTRY_PATH="__ENTRY_PATH__"
WORKING_DIR="__WORKING_DIR__"
ENV_FILE="__ENV_FILE__"
PORT="__PORT__"
OWNER="__USER__"
INTERPRETER="__INTERPRETER__"
case "$INTERPRETER" in __*__) INTERPRETER="node";; esac

# ─── Guard de handoff de puerto ──────────────────────────
# Antes de arrancar, esperar (acotado) a que el PORT quede libre. Un restart de nuestra propia
# app libera el puerto en <2s; pero si un proceso AJENO (p. ej. un git-clone/legacy en el mismo
# host) sigue reteniendolo, arrancar aqui provocaria un crash-loop EADDRINUSE hasta que se
# libere. En ese caso fallamos LIMPIO nombrando el puerto, en vez de reintentar en silencio.
# (Incidente 2026-07-22: cutover de agenda -> 254 EADDRINUSE en :3020 -> ~1h de archivos sin servir para
# los consumidores del file server servidos via ese puerto.)
# Timeout configurable con PORT_FREE_TIMEOUT (segundos, default 15).
wait_port_free() {
    local port="$1"
    case "$port" in ''|*[!0-9]*) return 0 ;; esac   # sin puerto numerico conocido, nada que verificar
    local tries=0 max="${PORT_FREE_TIMEOUT:-15}"
    # Probe TCP portable (bash /dev/tcp): subshell que conecta y cierra sin fugar fd. Exito =
    # puerto ocupado (alguien escucha); fallo = libre (connection refused).
    while (: < "/dev/tcp/127.0.0.1/$port") 2>/dev/null; do
        tries=$((tries + 1))
        if [ "$tries" -ge "$max" ]; then
            echo "ERROR: el puerto :$port sigue ocupado tras ${max}s." >&2
            echo "  Un proceso ajeno retiene :$port (un legacy/git-clone sin detener?)." >&2
            echo "  Detenlo antes de desplegar para evitar un crash-loop EADDRINUSE en el arranque." >&2
            if command -v ss >/dev/null 2>&1; then ss -ltnp "sport = :$port" >&2 2>/dev/null || true; fi
            return 1
        fi
        sleep 1
    done
    return 0
}

# >>> macss_ecosystem_cwd (#148). El mismo bloque está en Install-NodeApi.sh,
# Manage-NodeProcess.sh y ReleaseCheck-NodeApi.sh; Pm2EcosystemCwd.Tests.ps1 comprueba que las
# tres copias son idénticas.
#
# Cada app del ecosystem de pm2 tiene que declarar un cwd absoluto que sea 'current' o una carpeta
# dentro, y su script (resuelto contra ese cwd, como pm2) no puede caer en <app>/releases/. Si no,
# pm2 registra el release físico, y un 'pm2 restart', un 'pm2 resurrect' o un rollback siguen
# corriendo ese release sin ninguna señal (#110).
#
# El archivo se evalúa como pm2 lo evalúa un momento después, así que no agrega ejecución de
# código: un .json como expresión JavaScript con vm (sin el BOM, timeout de 1 s), un .cjs/.js con
# require, desde la carpeta del release (pm2 corre desde 'current', que resuelve a la misma carpeta
# física; un .json sin require ni module, que no son globales donde pm2 lo evalúa). Las líneas del
# programa empiezan con MACSS_ECO: para ignorar lo que imprima el propio
# ecosystem. 'timeout 30' acota la evaluación: el instalador la hace con el bloqueo de la app.

# macss_ecosystem_eval <dir> <current>: deja en MACSS_ECO_FILE el ecosystem que usa pm2 en <dir>
# (.json, luego .cjs, luego .js; vacío si no hay), en MACSS_ECO_RC 0 (pasa o no hay), 7 (una app
# no cumple) u 8 (no se pudo evaluar), y en MACSS_ECO_OUT las apps que no cumplen, una por línea
# ('  - <app>: <problema>'), o por qué no se pudo evaluar.
macss_ecosystem_eval() {
    local dir="$1" current="${2%/}" f out="" rc=0 to=""
    MACSS_ECO_FILE=""
    MACSS_ECO_RC=0
    MACSS_ECO_OUT=""
    for f in ecosystem.config.json ecosystem.config.cjs ecosystem.config.js; do
        if [ -f "$dir/$f" ]; then MACSS_ECO_FILE="$f"; break; fi
    done
    [ -n "$MACSS_ECO_FILE" ] || return 0
    if ! command -v node >/dev/null 2>&1; then
        MACSS_ECO_RC=8
        MACSS_ECO_OUT="node no está en el PATH"
        return 0
    fi
    if command -v timeout >/dev/null 2>&1; then to="timeout 30"; fi
    out="$(cd "$dir" && $to node -e '
        const path = require("path"), fs = require("fs"), vm = require("vm");
        const [file, cur0] = process.argv.slice(1);
        const say = s => fs.writeSync(1, "MACSS_ECO:" + String(s).replace(/[\r\n]+/g, " ") + "\n");
        const cannot = e => { say((e && e.message) || e); process.exit(2); };
        process.on("uncaughtException", cannot);
        const norm = p => path.posix.normalize(p).replace(/\/+$/, "") || "/";
        const inside = (p, d) => p === d || p.startsWith(d + "/");
        const current = norm(cur0);
        const full = path.resolve(file);
        let cfg;
        try {
            if (file.endsWith(".json")) {
                const src = fs.readFileSync(full, "utf8").replace(/^\uFEFF/, "");
                // pm2 lo evalúa desde su módulo: require, module y exports no son globales allí.
                ["require", "module", "exports", "__filename", "__dirname"].forEach(k => { delete globalThis[k]; });
                cfg = vm.runInThisContext("(" + src + ")", { filename: full, displayErrors: false, timeout: 1000 });
            } else {
                cfg = require(full);
            }
        } catch (e) { cannot(e); }
        if (cfg === null || typeof cfg !== "object") cannot(file + " no define un objeto con apps, y pm2 no podría cargarlo");
        const list = cfg.apps || cfg.pm2 || cfg;
        const apps = Array.isArray(list) ? list : [list];
        const releases = [norm(path.posix.dirname(current) + "/releases")];
        try { releases.push(fs.realpathSync(releases[0])); } catch (e) {}
        let bad = 0;
        apps.forEach((a, i) => {
            const s = a && (a.script || a.cmd || a.command);
            const name = (a && a.name) || (s ? path.posix.basename(String(s), path.posix.extname(String(s))) : "") || "#" + (i + 1);
            if (!s) {
                const esm = cfg.default !== undefined ? ": parece un módulo ESM (export default), y pm2 lo carga con require; use ecosystem.config.cjs con module.exports" : "";
                cannot("la app " + name + " no declara script, y pm2 no podría arrancarla" + esm);
            }
            const c = a.cwd;
            const n = typeof c === "string" && c.startsWith("/") ? norm(c) : "";
            let why = "";
            if (n === "" || !inside(n, current)) {
                why = c === undefined ? "sin cwd" : "cwd " + JSON.stringify(c);
            } else if (String(s).indexOf(" ") < 0) {
                const exec = norm(path.posix.resolve(n, String(s)));
                if (releases.some(r => inside(exec, r))) why = "script " + JSON.stringify(s) + " dentro de releases/";
            }
            if (why) { bad++; say("  - " + name + ": " + why); }
        });
        process.exit(bad ? 1 : 0);
    ' "$MACSS_ECO_FILE" "$current" 2>&1)" || rc=$?
    MACSS_ECO_OUT="$(printf '%s\n' "$out" | sed -n 's/^MACSS_ECO://p')"
    case "$rc" in
        0) ;;
        1) MACSS_ECO_RC=7 ;;
        124)
            MACSS_ECO_RC=8
            MACSS_ECO_OUT="su evaluación no terminó en 30 s"
            ;;
        *)
            MACSS_ECO_RC=8
            [ -n "$MACSS_ECO_OUT" ] || MACSS_ECO_OUT="node terminó con código $rc"
            ;;
    esac
    return 0
}

# macss_ecosystem_cwd <dir> <current> [enforce|warn]: 0 si el ecosystem de <dir> pasa (o no hay);
# si no, el mensaje en stderr y 7 u 8 (ver macss_ecosystem_eval). Con warn solo avisa y devuelve
# 0: es la vuelta automática a un release que ya corría así, y no se puede dejar sin arrancar.
macss_ecosystem_cwd() {
    local dir="$1" current="${2%/}" mode="${3:-enforce}" level="ERROR"
    macss_ecosystem_eval "$dir" "$current"
    [ "$MACSS_ECO_RC" = 0 ] && return 0
    [ "$mode" = "warn" ] && level="AVISO"
    if [ "$MACSS_ECO_RC" = 7 ]; then
        echo "$level: $MACSS_ECO_FILE no declara un cwd dentro de $current, o tiene el script en releases/, en estas apps de pm2:" >&2
        printf '%s\n' "$MACSS_ECO_OUT" >&2
        echo "  Así pm2 registra el directorio físico del release, y un 'pm2 restart', un 'pm2 resurrect'" >&2
        echo "  o un rollback seguirían corriendo ese release (#110). Corríjalo de una de estas formas:" >&2
        echo "    - declare cwd: '$current' (o una carpeta dentro de current) en cada app de $MACSS_ECO_FILE," >&2
        echo "      con su script dentro de current o relativo a él;" >&2
        echo "    - o declare runtime.processes en publish.yaml: el ecosystem.config.json que genera el módulo" >&2
        echo "      ya lo declara (y tiene prioridad sobre $MACSS_ECO_FILE, que puede quitar del repositorio)." >&2
    else
        echo "$level: no se pudo evaluar $MACSS_ECO_FILE para revisar el cwd de sus apps: $MACSS_ECO_OUT" >&2
        echo "  Se evalúa como lo hace pm2 (un .json como expresión JavaScript, un .cjs/.js con require):" >&2
        echo "  pm2 tampoco podría cargarlo así." >&2
    fi
    if [ "$mode" = "warn" ]; then
        echo "  Se arranca igual: es la vuelta a un release que ya corría así." >&2
        return 0
    fi
    return "$MACSS_ECO_RC"
}
# <<< macss_ecosystem_cwd

echo "Configurando process manager: $PROCESS_MANAGER"

# ═══════════════════════════════════════════════════════
# SYSTEMD
# ═══════════════════════════════════════════════════════
if [ "$PROCESS_MANAGER" = "systemd" ]; then

    SERVICE_FILE="/etc/systemd/system/${NAME}.service"

    if [ "$INTERPRETER" = "none" ]; then
        UNIT_KIND="API"
        EXEC_START="$ENTRY_PATH"
    else
        UNIT_KIND="Node.js API"
        EXEC_START="$NODE_BIN $ENTRY_PATH"
    fi

    echo "Generando unit file: $SERVICE_FILE"

    sudo tee "$SERVICE_FILE" > /dev/null <<EOF
[Unit]
Description=$NAME $UNIT_KIND
After=network.target

[Service]
Type=simple
User=$OWNER
WorkingDirectory=$WORKING_DIR
EnvironmentFile=$ENV_FILE
ExecStart=$EXEC_START
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal
SyslogIdentifier=$NAME

# Security hardening
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=$WORKING_DIR
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

    echo "Recargando systemd..."
    sudo systemctl daemon-reload

    echo "Reiniciando servicio $NAME..."
    sudo systemctl restart "$NAME"

    echo "Habilitando auto-inicio..."
    sudo systemctl enable "$NAME" 2>/dev/null

    # Verificar estado
    sleep 2
    if systemctl is-active --quiet "$NAME"; then
        echo "Servicio $NAME activo (systemd)"
    else
        echo "ERROR: Servicio $NAME no pudo iniciar" >&2
        sudo journalctl -u "$NAME" --no-pager -n 20
        exit 1
    fi

# ═══════════════════════════════════════════════════════
# PM2
# ═══════════════════════════════════════════════════════
elif [ "$PROCESS_MANAGER" = "pm2" ]; then

    if ! command -v pm2 >/dev/null 2>&1; then
        echo "ERROR: PM2 is not installed. Install with: npm install -g pm2" >&2
        exit 1
    fi

    cd "$WORKING_DIR"

    # Config-as-code file resolution (ADR 0005): prefer the generated JSON (pm2 loads it
    # natively — no CommonJS/ESM trap in a "type":"module" project), then .cjs (ESM-safe
    # escape hatch for computed configs), then legacy .js (CommonJS). First existing wins.
    ECOSYSTEM_FILE=""
    for _eco_cand in ecosystem.config.json ecosystem.config.cjs ecosystem.config.js; do
        if [ -f "$WORKING_DIR/$_eco_cand" ]; then
            ECOSYSTEM_FILE="$WORKING_DIR/$_eco_cand"
            break
        fi
    done

    if [ -n "$ECOSYSTEM_FILE" ]; then
        # Config-as-code path: declarative process topology (one or more apps).
        # Process names, cwd and env are owned by the config-as-code file, not by CLI flags.
        echo "Using config-as-code: $ECOSYSTEM_FILE"

        # Delete + start: el registro de pm2 se rehace en cada deploy con lo que declare el
        # ecosystem del release nuevo (nombres, cwd, env). pm2 solo sigue el symlink 'current'
        # en un restart/reload/resurrect si el app tiene cwd = .../current: sin cwd, pm2 lo
        # resuelve contra process.cwd() del CLI, que Node entrega ya resuelto (getcwd), y el
        # app queda anclado a releases/<release> (#110). El ecosystem.config.json generado
        # siempre declara cwd; cualquier ecosystem se revisa aquí, antes del delete (#148): si
        # no pasa, sale con 7 u 8 y los procesos quedan como estaban. Un despliegue ya lo revisó
        # antes de mover 'current'; esto cubre el rollback. En la vuelta automática de un
        # rollback (__ECOSYSTEM_CHECK__=warn) solo se avisa: el release de origen ya corría así y
        # no puede quedar sin arrancar.
        ECO_CHECK="__ECOSYSTEM_CHECK__"
        case "$ECO_CHECK" in warn) ;; *) ECO_CHECK="enforce";; esac
        ECO_RC=0
        macss_ecosystem_cwd "$WORKING_DIR" "$WORKING_DIR" "$ECO_CHECK" || ECO_RC=$?
        if [ "$ECO_RC" != 0 ]; then
            echo "  pm2 no se tocó: los procesos siguen como estaban." >&2
            exit "$ECO_RC"
        fi
        pm2 delete "$ECOSYSTEM_FILE" >/dev/null 2>&1 || true
        wait_port_free "$PORT" || exit 1
        pm2 start "$ECOSYSTEM_FILE" --update-env

        # Persist the process list so 'pm2 startup' can resurrect it after a reboot.
        pm2 save

        # The ecosystem file owns the app names, so verify the whole list instead of $NAME.
        # The authoritative liveness check is the healthcheck that runs after this script.
        sleep 2
        if pm2 jlist | grep -q '"status":"errored"'; then
            echo "ERROR: at least one PM2 app is in 'errored' state" >&2
            pm2 logs --nostream --lines 20
            exit 1
        fi
        echo "PM2 apps started from config-as-code"
    else
        # Direct path (backward compatible): a single process started imperatively.

        # Carga de prueba del .env ANTES de tocar el proceso que corre (issue #151). Mas abajo se
        # carga con 'set -a; . "$ENV_FILE"', y con 'set -e' una linea que bash no acepta como
        # asignacion (CLAVE=dos palabras: ejecuta 'palabras', 127) terminaba el script despues de
        # 'pm2 delete': la app quedaba caida hasta corregirlo a mano. Probarla en un subshell
        # falla aqui, con el proceso anterior todavia en linea. -Plan y -Apply ya revisan el env
        # file local; esto cubre shared/.env y cualquier archivo editado en el servidor.
        # El mensaje de bash no se muestra (puede citar parte de un valor): solo linea y clave.
        if [ -f "$ENV_FILE" ]; then
            set +e
            ENV_LOAD_ERR="$( (set -e; set -a; . "$ENV_FILE") 2>&1 >/dev/null )"
            ENV_LOAD_RC=$?
            set -e
            if [ "$ENV_LOAD_RC" -ne 0 ]; then
                ENV_BAD_LINE="$(printf '%s\n' "$ENV_LOAD_ERR" | sed -nE 's/.*: line ([0-9]+): .*/\1/p' | head -n 1)"
                ENV_BAD_KEY=""
                if [ -n "$ENV_BAD_LINE" ]; then
                    ENV_BAD_KEY="$(sed -n "${ENV_BAD_LINE}p" "$ENV_FILE" | sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/p')"
                fi
                echo "ERROR: bash no puede cargar $ENV_FILE como asignaciones CLAVE=valor (codigo $ENV_LOAD_RC)." >&2
                if [ -n "$ENV_BAD_LINE" ]; then
                    echo "  Cerca de la linea $ENV_BAD_LINE${ENV_BAD_KEY:+ ($ENV_BAD_KEY)}." >&2
                fi
                echo "  Ponga entre comillas simples los valores con espacios o caracteres de shell: CLAVE='valor con espacios'." >&2
                echo "  El proceso $NAME no se toco: sigue corriendo con su configuracion anterior." >&2
                exit 1
            fi
        fi

        # Remove a previous process with the same name to force a clean start.
        if pm2 describe "$NAME" >/dev/null 2>&1; then
            echo "Removing existing PM2 process: $NAME"
            pm2 delete "$NAME" || true
        fi

        echo "Starting with PM2: $NAME"

        # Load environment variables from the .env file before starting.
        if [ -f "$ENV_FILE" ]; then
            set -a
            . "$ENV_FILE"
            set +a
        fi

        wait_port_free "$PORT" || exit 1

        # Binario nativo: sin interprete, o pm2 intentaria ejecutarlo con node.
        INTERPRETER_ARGS=()
        if [ "$INTERPRETER" = "none" ]; then
            INTERPRETER_ARGS=(--interpreter none)
        fi

        pm2 start "$ENTRY_PATH" \
            --name "$NAME" \
            --cwd "$WORKING_DIR" \
            "${INTERPRETER_ARGS[@]}" \
            --update-env

        pm2 save

        sleep 2
        if pm2 describe "$NAME" | grep -q "online"; then
            echo "Process $NAME online (PM2)"
        else
            echo "ERROR: Process $NAME failed to start" >&2
            pm2 logs "$NAME" --nostream --lines 20
            exit 1
        fi
    fi

else
    echo "ERROR: Process manager no reconocido: $PROCESS_MANAGER (usar: systemd | pm2)" >&2
    exit 1
fi

echo "PROCESS:started"
