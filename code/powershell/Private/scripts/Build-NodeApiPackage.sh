#!/usr/bin/env bash
# Build-NodeApiPackage.sh (ADR 0003, ADR 0031, ADR 0034)
# Builds the deploy package of a Node API from a commit, in an EPHEMERAL Linux temp dir
# (mktemp -d). It never touches the developer's project folder, and never runs npm or pnpm over
# drvfs (/mnt/c) when invoked from WSL on a Windows host: native modules (*.node) are compiled for
# Linux.
#
# Positional args (all required: the module resolves them, the script does not guess):
#   $1 = SRC_TAR      the commit's tree (git archive HEAD, tracked files only): the component
#                     subtree with npm, the whole repository with pnpm
#   $2 = ENTRYPOINT   entrypoint path relative to the component (dist/main.js, server.js)
#   $3 = OUT_TARBALL  output .tar.gz path
#   $4 = MODE         source (runtime.build: false) | build (runtime.build: true)
#   $5 = PM           npm | pnpm@X.Y.Z (the packageManager field, Resolve-NodeApiPackageManager)
#   $6 = COMPONENT    the component folder inside SRC_TAR ('.' for npm)
#
# Three stages, one function each:
#   prepare_tree       unpack the commit into the temp dir; check the entrypoint (source) and,
#                      with npm, the lockfile
#   install_and_build  npm   source: npm ci --omit=dev
#                            build:  npm ci (with devDependencies) + npm run build + npm ci --omit=dev
#                      pnpm  npm install --prefix <tmp>/pm pnpm@X.Y.Z, then in the component:
#                            pnpm install --frozen-lockfile (both modes) [+ pnpm run build]
#                            + pnpm --filter . deploy --prod --config.force-legacy-deploy=false <tmp>/prod;
#                            the component's node_modules is replaced by the deploy folder's
#   package_release    check the entrypoint; write the tarball from the component folder
#
# With pnpm, the frozen install runs in both modes because pnpm deploy alone does not compare
# patchedDependencies with the lockfile: a patch missing from the lockfile would ship unpatched,
# with exit code 0. pnpm's own messages are shown as they are.
#
# Native modules are not inspected: npm and pnpm compile them here, on Linux, and packages that
# ship prebuilds for several platforms pick theirs at runtime. If the app loads a wrong binary, its
# /health fails (ADR 0031).
#
# The only touch points outside the temp dir are reading SRC_TAR, writing OUT_TARBALL and the
# package manager's own cache or store in the build environment's home folder.
#
# Exit codes: 2 bad MODE or PM, or the component is not in the commit, 3 entrypoint not in the
# commit (source), 4 no node_modules, 5 no lockfile (npm), 6 the build did not produce the
# entrypoint, 8 the temp dir is not on a Linux filesystem, 9 node missing, 10 npm ci,
# 11 npm run build / pnpm run build, 12 npm ci --omit=dev, 13 installing pnpm,
# 14 pnpm install --frozen-lockfile, 15 pnpm deploy.
set -euo pipefail

SRC_TAR="${1:?missing SRC_TAR}"
ENTRYPOINT="${2:?missing ENTRYPOINT}"
OUT_TARBALL="${3:?missing OUT_TARBALL}"
MODE="${4:?missing MODE}"
PM="${5:?missing PM}"
COMPONENT="${6:?missing COMPONENT}"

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
case "$PM" in
  npm|pnpm@[0-9]*.[0-9]*.[0-9]*) ;;
  *) fail 2 "unknown PM '$PM' (expected: npm | pnpm@X.Y.Z)." ;;
esac

BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT
SRC_DIR="$BUILD_DIR/src"      # the commit's tree
APP_DIR="$SRC_DIR/$COMPONENT" # the component: every command runs here and the package comes from here
PM_DIR="$BUILD_DIR/pm"        # pnpm, installed for this build only
PROD_DIR="$BUILD_DIR/prod"    # pnpm deploy output: the production node_modules

# ── 1. prepare_tree ──────────────────────────────────────────────────────────
prepare_tree() {
  case "$BUILD_DIR" in
    /mnt/*) fail 8 "the temp dir '$BUILD_DIR' is on a Windows drive; set TMPDIR to a Linux path." ;;
  esac
  echo "Build dir: $BUILD_DIR (Linux filesystem, removed at the end)"

  mkdir -p "$SRC_DIR"
  tar -xf "$SRC_TAR" -C "$SRC_DIR"
  [ -d "$APP_DIR" ] || fail 2 "the component folder '$COMPONENT' has no versioned files in the commit."

  # build:false ships the source as is: the entrypoint must be a tracked file.
  if [ "$MODE" = source ] && [ ! -f "$APP_DIR/$ENTRYPOINT" ]; then
    fail 3 "entrypoint '$ENTRYPOINT' is not versioned in git (absent from HEAD)."
  fi

  # npm ci needs a committed lockfile for a reproducible install. With pnpm, the frozen install
  # says itself when pnpm-lock.yaml is missing or out of date.
  if [ "$PM" = npm ] && [ ! -f "$APP_DIR/package-lock.json" ] && [ ! -f "$APP_DIR/npm-shrinkwrap.json" ]; then
    fail 5 "no package-lock.json (nor npm-shrinkwrap.json) is versioned in HEAD." \
           "      Publish-NodeApi uses 'npm ci' for a reproducible install, which requires the lockfile." \
           "      Fix: commit the lockfile in the project repo:" \
           "        1) remove 'package-lock.json' from .gitignore" \
           "        2) git add package-lock.json && git commit" \
           "        3) re-run Publish-NodeApi -Apply"
  fi
}

# ── 2. install_and_build ─────────────────────────────────────────────────────
check_entrypoint_built() {
  if [ ! -f "$ENTRYPOINT" ]; then
    fail 6 "the build finished but did not produce the entrypoint '$ENTRYPOINT'." \
           "      Check tsconfig.json (outDir) and runtime.entrypoint in publish.yaml."
  fi
  echo "Build OK ($ENTRYPOINT)"
}

install_npm() {
  if [ "$MODE" = build ]; then
    echo "npm ci (with devDependencies)..."
    npm ci --include=dev --no-audit --no-fund || fail 10 "npm ci failed (exit $?)."
    echo "npm run build..."
    npm run build || fail 11 "npm run build failed (exit $?)."
    check_entrypoint_built
  fi
  echo "npm ci --omit=dev (production)..."
  npm ci --omit=dev --no-audit --no-fund || fail 12 "npm ci --omit=dev failed (exit $?)."
}

install_pnpm() {
  echo "npm install --prefix $PM_DIR $PM..."
  (cd "$BUILD_DIR" && npm install --prefix "$PM_DIR" --no-audit --no-fund "$PM") \
    || fail 13 "npm install --prefix $PM_DIR $PM failed (exit $?)."
  export PATH="$PM_DIR/node_modules/.bin:$PATH"
  echo "pnpm $(pnpm -v) (build)"
  echo "pnpm install --frozen-lockfile..."
  pnpm install --frozen-lockfile || fail 14 "pnpm install --frozen-lockfile failed (exit $?): pnpm's message is above."
  if [ "$MODE" = build ]; then
    echo "pnpm run build..."
    pnpm run build || fail 11 "pnpm run build failed (exit $?)."
    check_entrypoint_built
  fi
  echo "pnpm --filter . deploy --prod --config.force-legacy-deploy=false $PROD_DIR..."
  pnpm --filter . deploy --prod --config.force-legacy-deploy=false "$PROD_DIR" \
    || fail 15 "pnpm deploy failed (exit $?): pnpm's message is above."
  # node_modules comes from the deploy folder: the component's own links into the workspace root,
  # which is not shipped. The build output stays the component's: pnpm deploy copies only what
  # pnpm pack would publish, and a .gitignore or a 'files' field can leave dist out.
  rm -rf node_modules
  if [ -d "$PROD_DIR/node_modules" ]; then mv "$PROD_DIR/node_modules" node_modules; fi
}

install_and_build() {
  cd "$APP_DIR"
  # The plan already compared this node's major with the server's (Get-NodeApiNodeMajorCheck).
  command -v node >/dev/null 2>&1 || fail 9 "node is not installed in the build environment."
  echo "Node $(node -v) (build)"
  case "$PM" in
    npm) install_npm ;;
    *)   install_pnpm ;;
  esac
  if [ ! -d node_modules ]; then
    fail 4 "node_modules missing after installing the production dependencies."
  fi
}

# ── 3. package_release ───────────────────────────────────────────────────────
package_release() {
  cd "$APP_DIR"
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
