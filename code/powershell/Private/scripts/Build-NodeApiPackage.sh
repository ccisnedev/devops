#!/usr/bin/env bash
# Build-NodeApiPackage.sh (ADR 0003, ADR 0031)
# Builds the deploy package of a Node API from a commit, in an EPHEMERAL Linux temp dir
# (mktemp -d). It never touches the developer's project folder, and never runs npm over drvfs
# (/mnt/c) when invoked from WSL on a Windows host: native modules (*.node) are compiled for Linux.
#
# Positional args:
#   $1 = SRC_TAR      the commit's tree (git archive HEAD, tracked files only)
#   $2 = ENTRYPOINT   entrypoint relative path (dist/main.js, server.js)
#   $3 = OUT_TARBALL  output .tar.gz path
#   $4 = MODE         source (runtime.build: false, default) | build (runtime.build: true)
#
# Three stages, one function each, so a different package manager (pnpm workspaces, issue #191)
# replaces install_and_build (and, if it needs the workspace root, prepare_tree) only:
#   prepare_tree       unpack the commit into the temp dir; check the lockfile
#   install_and_build  source: npm ci --omit=dev
#                      build:  npm ci (with devDependencies) + npm run build + npm ci --omit=dev
#   package_release    check the entrypoint; write the tarball
#
# Native modules are not inspected: npm ci compiles them here, on Linux, and packages that ship
# prebuilds for several platforms pick theirs at runtime. If the app loads a wrong binary, its
# /health fails (ADR 0031).
#
# The only touch points outside the temp dir are reading SRC_TAR and writing OUT_TARBALL.
#
# Exit codes: 2 bad MODE, 3 entrypoint not in the commit (source), 4 no node_modules,
# 5 no lockfile, 6 the build did not produce the entrypoint, 8 the temp dir is not on a Linux
# filesystem, 9 node missing, 10 npm ci, 11 npm run build, 12 npm ci --omit=dev.
set -euo pipefail

SRC_TAR="${1:?missing SRC_TAR}"
ENTRYPOINT="${2:?missing ENTRYPOINT}"
OUT_TARBALL="${3:?missing OUT_TARBALL}"
MODE="${4:-source}"

fail() {
  local code="$1"; shift
  local line
  for line in "$@"; do echo "ERROR: $line" >&2; done
  exit "$code"
}

case "$MODE" in
  source|build) ;;
  *) fail 2 "unknown MODE '$MODE' (expected: source | build)." ;;
esac

BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

# ── 1. prepare_tree ──────────────────────────────────────────────────────────
prepare_tree() {
  case "$BUILD_DIR" in
    /mnt/*) fail 8 "the temp dir '$BUILD_DIR' is on a Windows drive; set TMPDIR to a Linux path." ;;
  esac
  echo "Build dir: $BUILD_DIR (Linux filesystem, removed at the end)"

  tar -xf "$SRC_TAR" -C "$BUILD_DIR"

  # build:false ships the source as is: the entrypoint must be a tracked file.
  if [ "$MODE" = source ] && [ ! -f "$BUILD_DIR/$ENTRYPOINT" ]; then
    fail 3 "entrypoint '$ENTRYPOINT' is not versioned in git (absent from HEAD)."
  fi

  # npm ci needs a committed lockfile for a reproducible install.
  if [ ! -f "$BUILD_DIR/package-lock.json" ] && [ ! -f "$BUILD_DIR/npm-shrinkwrap.json" ]; then
    fail 5 "no package-lock.json (nor npm-shrinkwrap.json) is versioned in HEAD." \
           "      Publish-NodeApi uses 'npm ci' for a reproducible install, which requires the lockfile." \
           "      Fix: commit the lockfile in the project repo:" \
           "        1) remove 'package-lock.json' from .gitignore" \
           "        2) git add package-lock.json && git commit" \
           "        3) re-run Publish-NodeApi -Apply"
  fi
}

# ── 2. install_and_build ─────────────────────────────────────────────────────
install_and_build() {
  cd "$BUILD_DIR"
  # The plan already compared this node's major with the server's (Get-NodeApiNodeMajorCheck).
  command -v node >/dev/null 2>&1 || fail 9 "node is not installed in the build environment."
  echo "Node $(node -v) (build)"
  if [ "$MODE" = build ]; then
    echo "npm ci (with devDependencies)..."
    npm ci --include=dev --no-audit --no-fund || fail 10 "npm ci failed (exit $?)."
    echo "npm run build..."
    npm run build || fail 11 "npm run build failed (exit $?)."
    if [ ! -f "$ENTRYPOINT" ]; then
      fail 6 "the build finished but did not produce the entrypoint '$ENTRYPOINT'." \
             "      Check tsconfig.json (outDir) and runtime.entrypoint in publish.yaml."
    fi
    echo "Build OK ($ENTRYPOINT)"
  fi
  echo "npm ci --omit=dev (production)..."
  npm ci --omit=dev --no-audit --no-fund || fail 12 "npm ci --omit=dev failed (exit $?)."
  if [ ! -d node_modules ]; then
    fail 4 "node_modules missing after 'npm ci --omit=dev'."
  fi
}

# ── 3. package_release ───────────────────────────────────────────────────────
package_release() {
  cd "$BUILD_DIR"
  local items=()
  if [ "$MODE" = build ]; then
    # The compiled output (the entrypoint's top folder: dist/main.js -> dist), production
    # node_modules, package.json, and the pm2 ecosystem file when it is versioned (the same
    # names Manage-NodeProcess.sh looks for: .json, .cjs, .js).
    items=("${ENTRYPOINT%%/*}" node_modules package.json)
    local eco
    for eco in ecosystem.config.json ecosystem.config.cjs ecosystem.config.js; do
      if [ -f "$eco" ]; then items+=("$eco"); fi
    done
  else
    items=(.)
  fi

  if [ ! -f "$ENTRYPOINT" ]; then
    fail 6 "the package does not contain the entrypoint '$ENTRYPOINT'."
  fi

  tar -czf "$OUT_TARBALL" "${items[@]}"
  echo "OK: package built at $OUT_TARBALL"
}

prepare_tree
install_and_build
package_release
