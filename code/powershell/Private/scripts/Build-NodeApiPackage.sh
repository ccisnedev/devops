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
#   $5 = EXPECT_NODE_MAJOR  optional: the server's Node major; the node that runs npm ci must match it,
#                      because native modules are compiled for that node's ABI (empty = no check)
#
# Three stages, one function each, so a different package manager (pnpm workspaces, issue #191)
# replaces install_and_build (and, if it needs the workspace root, prepare_tree) only:
#   prepare_tree       unpack the commit into the temp dir; check the lockfile
#   install_and_build  source: npm ci --omit=dev
#                      build:  npm ci (with devDependencies) + npm run build + npm ci --omit=dev
#   package_release    check the entrypoint and that every *.node Linux loads is ELF; write the tarball
#
# The only touch points outside the temp dir are reading SRC_TAR and writing OUT_TARBALL.
#
# Exit codes: 2 bad MODE, 3 entrypoint not in the commit (source), 4 no node_modules,
# 5 no lockfile, 6 the build did not produce the entrypoint, 7 a *.node is not ELF,
# 8 the temp dir is not on a Linux filesystem, 9 node missing or not EXPECT_NODE_MAJOR, 10 npm ci, 11 npm run build, 12 npm ci --omit=dev.
set -euo pipefail

SRC_TAR="${1:?missing SRC_TAR}"
ENTRYPOINT="${2:?missing ENTRYPOINT}"
OUT_TARBALL="${3:?missing OUT_TARBALL}"
MODE="${4:-source}"
EXPECT_NODE_MAJOR="${5:-}"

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
  # The node that compiles the native modules is this one: check it is the server's major.
  command -v node >/dev/null 2>&1 || fail 9 "node is not installed in the build environment."
  local node_version node_major
  node_version="$(node -v)"
  node_major="${node_version#v}"; node_major="${node_major%%.*}"
  echo "Node $node_version (build)"
  if [ -n "$EXPECT_NODE_MAJOR" ] && [ "$node_major" != "$EXPECT_NODE_MAJOR" ]; then
    fail 9 "the build environment runs Node $node_major ($node_version) and the server runs Node $EXPECT_NODE_MAJOR:" \
           "      native modules compiled here would not match the server's ABI. Install Node $EXPECT_NODE_MAJOR here."
  fi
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
describe_binary() {
  case "$1" in
    4d5a*) echo "PE, a Windows binary" ;;
    feedface|feedfacf|cefaedfe|cffaedfe|cafebabe) echo "Mach-O, a macOS binary" ;;
    *) echo "unknown format, first bytes $1" ;;
  esac
}

# A folder or a file name that names a platform other than Linux. Name tokens are split by
# - _ . + (win32-x64, darwin-x64+arm64, oracledb-6.10.0-win32-x64.node).
OTHER_PLATFORMS='win32|darwin|freebsd|openbsd|sunos|aix|android'
names_other_platform() {
  local rel="/${1%.node}"
  printf '%s\n' "$rel" | grep -Eq "[/_.+-](${OTHER_PLATFORMS})([-_.+/][^/]*)?(/|\$)"
}

# The package a *.node belongs to: its nearest folder with a package.json ('.' for the app).
native_package_of() {
  local d
  d="$(dirname "$1")"
  while [ "$d" != "." ] && [ ! -f "$d/package.json" ]; do d="$(dirname "$d")"; done
  echo "$d"
}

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

  # Every *.node must load on the Linux server. A binary whose folder or file name names another
  # platform (prebuilds/win32-x64/node.napi.node, build/Release/oracledb-6.10.0-darwin-x64.node)
  # is a prebuild the package picks at runtime by platform: Linux does not load it, so it does
  # not block. But each package with native modules must bring at least one ELF: one with only
  # binaries for other platforms has nothing Linux can load.
  local f magic rel pkg elf=0 other=0
  local bad=()
  local -A pkg_elf=() pkg_other=()
  while IFS= read -r -d '' f; do
    rel="${f#./}"
    pkg="$(native_package_of "$rel")"
    magic="$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')"
    if [ "$magic" = "7f454c46" ]; then
      elf=$((elf + 1)); pkg_elf[$pkg]=1; continue
    fi
    if names_other_platform "$rel"; then
      other=$((other + 1))
      pkg_other[$pkg]="${pkg_other[$pkg]:-}${pkg_other[$pkg]:+, }${rel#"$pkg"/} ($(describe_binary "$magic"))"
      continue
    fi
    bad+=("$rel ($(describe_binary "$magic"))")
  done < <(find "${items[@]}" -type f -name '*.node' -print0)

  local only_other=()
  for pkg in "${!pkg_other[@]}"; do
    [ -n "${pkg_elf[$pkg]:-}" ] || only_other+=("$pkg: ${pkg_other[$pkg]}")
  done

  if [ "${#bad[@]}" -gt 0 ] || [ "${#only_other[@]}" -gt 0 ]; then
    if [ "${#bad[@]}" -gt 0 ]; then
      echo "ERROR: these native modules are not ELF (Linux) binaries and would not load on the server:" >&2
      for f in "${bad[@]}"; do echo "ERROR:   $f" >&2; done
    fi
    if [ "${#only_other[@]}" -gt 0 ]; then
      echo "ERROR: these packages bring native modules only for other platforms (no Linux ELF):" >&2
      for f in "${only_other[@]}"; do echo "ERROR:   $f" >&2; done
    fi
    fail 7 "the server loads only ELF binaries: each native module must be compiled on Linux by npm ci," \
           "      or the package must ship a Linux prebuild. A binary for another platform cannot be deployed."
  fi
  if [ "$other" -gt 0 ]; then
    echo "Native modules: $elf ELF, $other prebuilt for other platforms (ignored)"
  else
    echo "Native modules: $elf ELF"
  fi

  tar -czf "$OUT_TARBALL" "${items[@]}"
  echo "OK: package built at $OUT_TARBALL"
}

prepare_tree
install_and_build
package_release
