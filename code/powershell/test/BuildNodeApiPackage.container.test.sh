#!/usr/bin/env bash
# ADR 0003 (build:false), ADR 0031 (build:true), ADR 0034 (pnpm) — Behavioral test of Build-NodeApiPackage.sh in a clean
# Linux container (Docker). Proves the packaging logic:
#   - builds production node_modules in an EPHEMERAL dir (mktemp), never touching
#     the source working tree (no devDependency wipe, no node_modules left behind);
#   - honours --omit=dev (devDependencies absent from the package);
#   - packages the versioned source + node_modules into the output tarball;
#   - rejects an entrypoint that is not part of the source (exit 3);
#   - does not inspect native modules: a *.node for another platform is packaged as is (ADR 0031);
#   - build mode ships a versioned ecosystem.config.cjs;
#   - npm (ADR 0034): the tarball's file list is the one from before pnpm support; PM and MODE are
#     required and validated (exit 2);
#   - pnpm (ADR 0034), in build and source modes: a workspace with a root lockfile and a patch, the
#     API in apps/api depending on an internal package through workspace:*; the package ships dist
#     despite the package's own .gitignore, has no devDependencies and no symlink that leaves it,
#     and runs with the internal package and the patched code; the build log shows pnpm -v;
#   - pnpm: an outdated lockfile and four patch faults each fail at the frozen install (exit 14),
#     with no tarball and pnpm's ERR_PNPM_* message, in both modes.
#
# Usage: bash BuildNodeApiPackage.container.test.sh [path-to-Private/scripts]
# Requires: docker. Downloads node packages and pnpm from the npm registry.
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="node:22-bookworm-slim"
echo "Scripts dir: $SCRIPTS_DIR"

docker run --rm -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -euo pipefail -c '
  command -v git >/dev/null 2>&1 || { apt-get update -qq >/dev/null && apt-get install -y -qq git >/dev/null; }
  git config --global user.email t@t.io; git config --global user.name t; git config --global init.defaultBranch main

  # ── Fake SOURCE project: a prod dep (is-number) and a dev dep (left-pad) ──
  PROJ=/tmp/proj
  mkdir -p "$PROJ"; cd "$PROJ"
  cat > package.json <<EOF
{
  "name": "demo-api",
  "version": "1.0.0",
  "dependencies": { "is-number": "7.0.0" },
  "devDependencies": { "left-pad": "1.3.0" }
}
EOF
  cat > server.js <<EOF
const http = require("http");
http.createServer((_, r) => r.end("ok")).listen(process.env.PORT || 8080);
EOF
  # Generate the lockfile npm ci requires, then drop node_modules so the source
  # tree mirrors a real repo (node_modules gitignored, only the lock tracked).
  npm install --silent >/dev/null 2>&1
  rm -rf node_modules
  git init -q && git add -A && git commit -qm init
  git archive --format=tar -o /tmp/src.tar HEAD

  # ── Run the packaging script (as the cmdlet does: stdin via bash -s + args) ──
  bash -s -- /tmp/src.tar server.js /tmp/out.tar.gz source npm . < /scripts/Build-NodeApiPackage.sh

  # ── Assertions ──
  test -f /tmp/out.tar.gz                                   # tarball produced
  test ! -e "$PROJ/node_modules"                            # source tree NOT mutated (ephemeral build)

  mkdir -p /tmp/unpack && tar -xzf /tmp/out.tar.gz -C /tmp/unpack
  test -f /tmp/unpack/server.js                             # source entrypoint packaged
  test -f /tmp/unpack/package.json                          # manifest packaged
  test -d /tmp/unpack/node_modules/is-number               # prod dependency present
  test ! -e /tmp/unpack/node_modules/left-pad              # dev dependency omitted (--omit=dev)
  echo "  build + omit-dev + working-tree-intact: PASS"

  # ── Entrypoint validation: a non-versioned entrypoint must fail (exit 3) ──
  set +e
  bash -s -- /tmp/src.tar does-not-exist.js /tmp/out2.tar.gz source npm . < /scripts/Build-NodeApiPackage.sh >/dev/null 2>&1
  rc=$?
  set -e
  test "$rc" -eq 3                                          # rejects missing entrypoint
  test ! -e /tmp/out2.tar.gz                                # no tarball on failure
  echo "  entrypoint validation (exit 3): PASS"

  # ── Lockfile validation: source WITHOUT package-lock.json must fail (exit 5) ──
  NOLOCK=/tmp/nolock
  mkdir -p "$NOLOCK"; cd "$NOLOCK"
  echo "{\"name\":\"nolock\",\"version\":\"1.0.0\",\"dependencies\":{\"is-number\":\"7.0.0\"}}" > package.json
  cat > server.js <<EOF
const http = require("http");
http.createServer((_, r) => r.end("ok")).listen(process.env.PORT || 8080);
EOF
  git init -q && git add -A && git commit -qm init            # note: NO lockfile committed
  git archive --format=tar -o /tmp/nolock.tar HEAD
  set +e
  msg=$(bash -s -- /tmp/nolock.tar server.js /tmp/out3.tar.gz source npm . < /scripts/Build-NodeApiPackage.sh 2>&1)
  rc=$?
  set -e
  test "$rc" -eq 5                                          # rejects missing lockfile
  test ! -e /tmp/out3.tar.gz                                # no tarball on failure
  echo "$msg" | grep -q "package-lock.json"                 # actionable message mentions the lockfile
  echo "  lockfile validation (exit 5): PASS"

  # ── build mode (ADR 0031): npm ci + npm run build + npm ci --omit=dev, in the temp dir ──
  BPROJ=/tmp/bproj
  mkdir -p "$BPROJ"; cd "$BPROJ"
  cat > package.json <<EOF
{
  "name": "demo-ts",
  "version": "1.0.0",
  "scripts": { "build": "node build.js" },
  "dependencies": { "is-number": "7.0.0" },
  "devDependencies": { "left-pad": "1.3.0" }
}
EOF
  cat > build.js <<EOF
require("left-pad");                                        // the build sees devDependencies
const fs = require("fs");
fs.mkdirSync("dist", { recursive: true });
fs.writeFileSync("dist/main.js", "module.exports = 1;\n");
EOF
  mkdir -p src && echo "export {};" > src/main.ts
  npm install --silent >/dev/null 2>&1
  rm -rf node_modules
  git init -q && git add -A && git commit -qm init
  git archive --format=tar -o /tmp/bsrc.tar HEAD
  bash /scripts/Build-NodeApiPackage.sh /tmp/bsrc.tar dist/main.js /tmp/bout.tar.gz build npm .
  test ! -e "$BPROJ/node_modules" && test ! -e "$BPROJ/dist"  # source tree NOT mutated
  mkdir -p /tmp/bunpack && tar -xzf /tmp/bout.tar.gz -C /tmp/bunpack
  test -f /tmp/bunpack/dist/main.js                         # compiled entrypoint packaged
  test -f /tmp/bunpack/package.json
  test -d /tmp/bunpack/node_modules/is-number               # prod dependency present
  test ! -e /tmp/bunpack/node_modules/left-pad              # dev dependency omitted after the build
  test ! -e /tmp/bunpack/src && test ! -e /tmp/bunpack/build.js  # sources are not shipped
  echo "  build mode (npm ci + build + omit-dev): PASS"

  # ── build mode: a build that does not produce the entrypoint fails (exit 6) ──
  set +e
  bash /scripts/Build-NodeApiPackage.sh /tmp/bsrc.tar dist/server.js /tmp/bout2.tar.gz build npm . >/dev/null 2>&1
  rc=$?
  set -e
  test "$rc" -eq 6 && test ! -e /tmp/bout2.tar.gz
  echo "  build mode entrypoint validation (exit 6): PASS"

  # ── native modules are not inspected: a Windows *.node is packaged as is (ADR 0031) ──
  # A packed tarball (not a file: folder, which npm links): node_modules/pe-native is a real copy.
  rm -rf /tmp/pepkg /tmp/peproj && mkdir -p /tmp/pepkg/build/Release /tmp/peproj/vendor
  printf "MZ\x90\x00windows" > /tmp/pepkg/build/Release/addon.node
  echo "{\"name\":\"pe-native\",\"version\":\"1.0.0\"}" > /tmp/pepkg/package.json
  (cd /tmp/pepkg && npm pack --silent >/dev/null 2>&1) && mv /tmp/pepkg/pe-native-1.0.0.tgz /tmp/peproj/vendor/
  cd /tmp/peproj
  echo "{\"name\":\"peproj\",\"version\":\"1.0.0\",\"scripts\":{\"build\":\"node build.js\"},\"dependencies\":{\"pe-native\":\"file:vendor/pe-native-1.0.0.tgz\"}}" > package.json
  echo "module.exports = 1;" > server.js
  printf "require(\"fs\").mkdirSync(\"dist\",{recursive:true});require(\"fs\").writeFileSync(\"dist/main.js\",\"1\");\n" > build.js
  echo "module.exports = { apps: [] };" > ecosystem.config.cjs
  npm install --silent >/dev/null 2>&1 && rm -rf node_modules
  git init -q && git add -A && git commit -qm init && git archive --format=tar -o /tmp/pesrc.tar HEAD
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/pesrc.tar server.js /tmp/peout.tar.gz source npm . 2>&1) || { echo "$msg"; exit 1; }
  tar -tzf /tmp/peout.tar.gz | grep -q "node_modules/pe-native/build/Release/addon.node" || { echo "$msg"; exit 1; }
  if echo "$msg" | grep -q "ELF"; then echo "$msg"; exit 1; fi
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/pesrc.tar dist/main.js /tmp/peoutb.tar.gz build npm . 2>&1) || { echo "$msg"; exit 1; }
  tar -tzf /tmp/peoutb.tar.gz | grep -qx "ecosystem.config.cjs"   # build mode ships ecosystem.config.cjs too
  echo "  native modules not inspected (source and build) + ecosystem.config.cjs: PASS"
'

# ── ADR 0034: the package manager (npm regression, arguments, the pnpm pipeline) ──
# A quoted heredoc passed as an argument (not on stdin, which npm or pnpm could read), so the
# fixtures can use any quoting.
PNPM_VERSION="10.34.10"
PM_SCRIPT=$(cat <<'EOF'
set -euo pipefail
command -v git >/dev/null 2>&1 || { apt-get update -qq >/dev/null && apt-get install -y -qq git >/dev/null; }
git config --global user.email t@t.io; git config --global user.name t; git config --global init.defaultBranch main
BUILD=/scripts/Build-NodeApiPackage.sh

# Runs the script; leaves its output in $OUT and its exit code in $RC.
run_build() { set +e; OUT=$(bash "$BUILD" "$@" 2>&1); RC=$?; set -e; }
fail_with() { echo "FAIL: $1"; echo "$OUT"; exit 1; }

# ── npm: the tarball's file list is the one from before ADR 0034 ──
# Captured with the script of origin/main (11.0.0) on this same fixture. Local file: tarballs keep
# it deterministic (no registry).
mkdir -p /tmp/gpkg/dep /tmp/gpkg/dev /tmp/gold/vendor /tmp/gold/src
for p in dep dev; do
  echo "{\"name\":\"gold-$p\",\"version\":\"1.0.0\",\"main\":\"index.js\"}" > /tmp/gpkg/$p/package.json
  echo "module.exports = \"$p\";" > /tmp/gpkg/$p/index.js
  (cd /tmp/gpkg/$p && npm pack --silent >/dev/null 2>&1 && mv gold-$p-1.0.0.tgz /tmp/gold/vendor/)
done
cd /tmp/gold
echo '{"name":"gold","version":"1.0.0","scripts":{"build":"node build.js"},"dependencies":{"gold-dep":"file:vendor/gold-dep-1.0.0.tgz"},"devDependencies":{"gold-dev":"file:vendor/gold-dev-1.0.0.tgz"}}' > package.json
echo 'require("gold-dep");' > server.js
printf 'require("gold-dev");require("fs").mkdirSync("dist",{recursive:true});require("fs").writeFileSync("dist/main.js","1\\n");\n' > build.js
echo 'export {};' > src/main.ts
echo 'module.exports = { apps: [] };' > ecosystem.config.cjs
printf 'node_modules/\ndist/\n' > .gitignore
npm install --silent >/dev/null 2>&1 && rm -rf node_modules
git init -q && git add -A && git commit -qm init && git archive --format=tar -o /tmp/gold.tar HEAD
GOLD_SOURCE='./
./.gitignore
./build.js
./ecosystem.config.cjs
./node_modules/
./node_modules/.package-lock.json
./node_modules/gold-dep/
./node_modules/gold-dep/index.js
./node_modules/gold-dep/package.json
./package-lock.json
./package.json
./server.js
./src/
./src/main.ts
./vendor/
./vendor/gold-dep-1.0.0.tgz
./vendor/gold-dev-1.0.0.tgz'
GOLD_BUILD='dist/
dist/main.js
ecosystem.config.cjs
node_modules/
node_modules/.package-lock.json
node_modules/gold-dep/
node_modules/gold-dep/index.js
node_modules/gold-dep/package.json
package.json'
run_build /tmp/gold.tar server.js /tmp/gs.tar.gz source npm .
[ "$RC" -eq 0 ] || fail_with "npm source build"
[ "$(tar -tzf /tmp/gs.tar.gz | LC_ALL=C sort)" = "$GOLD_SOURCE" ] || fail_with "npm source file list changed"
run_build /tmp/gold.tar dist/main.js /tmp/gb.tar.gz build npm .
[ "$RC" -eq 0 ] || fail_with "npm build"
[ "$(tar -tzf /tmp/gb.tar.gz | LC_ALL=C sort)" = "$GOLD_BUILD" ] || fail_with "npm build file list changed"
echo "  npm: same tarball file lists as before ADR 0034 (source and build): PASS"

# ── Arguments: nothing is guessed ──
run_build /tmp/gold.tar server.js /tmp/ga.tar.gz source
[ "$RC" -ne 0 ] && [ ! -e /tmp/ga.tar.gz ] || fail_with "missing PM accepted"
run_build /tmp/gold.tar server.js /tmp/ga.tar.gz source yarn@4.1.0 .
[ "$RC" -eq 2 ] && [ ! -e /tmp/ga.tar.gz ] || fail_with "yarn accepted"
run_build /tmp/gold.tar server.js /tmp/ga.tar.gz source pnpm@latest .
[ "$RC" -eq 2 ] && [ ! -e /tmp/ga.tar.gz ] || fail_with "pnpm@latest accepted"
run_build /tmp/gold.tar server.js /tmp/ga.tar.gz deploy npm .
[ "$RC" -eq 2 ] && [ ! -e /tmp/ga.tar.gz ] || fail_with "unknown MODE accepted"
echo "  arguments: PM and MODE are required and validated (exit 2): PASS"

# ── pnpm: a workspace with a root lockfile and a patch, the API in apps/api ──
npm install --prefix /tmp/harness "pnpm@$PNPM_VERSION" --no-audit --no-fund >/dev/null 2>&1
HP=/tmp/harness/node_modules/.bin/pnpm   # only to write the fixtures' lockfiles

# make_ws DIR: writes the workspace (no git yet). The API depends on @ws/greet through
# workspace:*, on is-number (patched) and, for the build only, on left-pad.
make_ws() {
  rm -rf "$1"; mkdir -p "$1/apps/api/src" "$1/packages/greet" "$1/patches"; cd "$1"
  echo "{\"name\":\"ws-root\",\"private\":true,\"packageManager\":\"pnpm@$PNPM_VERSION\"}" > package.json
  cat > pnpm-workspace.yaml <<'YAML'
packages:
  - apps/*
  - packages/*
injectWorkspacePackages: true
patchedDependencies:
  is-number@7.0.0: patches/is-number@7.0.0.patch
YAML
  cat > patches/is-number@7.0.0.patch <<'PATCH'
diff --git a/index.js b/index.js
--- a/index.js
+++ b/index.js
@@ -16,3 +16,4 @@ module.exports = function(num) {
   }
   return false;
 };
+module.exports.patched = "patched-ok";
PATCH
  echo '{"name":"@ws/greet","version":"1.0.0","main":"index.js"}' > packages/greet/package.json
  echo 'module.exports = (n) => "hello " + n;' > packages/greet/index.js
  cat > apps/api/package.json <<'JSON'
{
  "name": "api",
  "version": "1.0.0",
  "scripts": { "build": "node build.js" },
  "dependencies": { "@ws/greet": "workspace:*", "is-number": "7.0.0" },
  "devDependencies": { "left-pad": "1.3.0" }
}
JSON
  echo 'const greet = require("@ws/greet"), isNumber = require("is-number"); console.log(greet("x"), isNumber.patched);' > apps/api/src/main.js
  cat > apps/api/build.js <<'JS'
require("left-pad");
const fs = require("fs");
fs.mkdirSync("dist", { recursive: true });
fs.copyFileSync("src/main.js", "dist/main.js");
JS
  echo 'module.exports = { apps: [] };' > apps/api/ecosystem.config.cjs
  printf 'dist/\nnode_modules/\n' > apps/api/.gitignore      # the package's own .gitignore lists dist
  echo 'node_modules/' > .gitignore
  "$HP" install --lockfile-only >/dev/null 2>&1
}
commit_ws() { cd "$1"; rm -rf .git; git init -q && git add -A && git commit -qm ws && git archive --format=tar -o "$2" HEAD; }

make_ws /tmp/ws && commit_ws /tmp/ws /tmp/ws.tar
[ -f /tmp/ws/pnpm-lock.yaml ] || { echo "FAIL: no fixture lockfile"; exit 1; }

# no_escaping_symlinks DIR: every symlink resolves inside DIR.
no_escaping_symlinks() {
  local root link target
  root=$(realpath "$1")
  while IFS= read -r link; do
    target=$(realpath -m "$link")
    case "$target" in "$root"/*) ;; *) echo "symlink leaves the release: $link -> $(readlink "$link")"; return 1 ;; esac
  done < <(find "$root" -type l)
}

for mode in build source; do
  if [ "$mode" = build ]; then entry=dist/main.js; else entry=src/main.js; fi
  out=/tmp/ws-$mode.tar.gz; dir=/tmp/ws-$mode
  run_build /tmp/ws.tar "$entry" "$out" "$mode" "pnpm@$PNPM_VERSION" apps/api
  [ "$RC" -eq 0 ] || fail_with "pnpm $mode build"
  echo "$OUT" | grep -qx "pnpm $PNPM_VERSION (build)" || fail_with "pnpm -v is not the declared version ($mode)"
  echo "$OUT" | grep -q "pnpm install --frozen-lockfile" || fail_with "no frozen install ($mode)"
  [ ! -e /tmp/ws/node_modules ] && [ ! -e /tmp/ws/apps/api/node_modules ] && [ ! -e /tmp/ws/apps/api/dist ] || fail_with "the workspace folder was touched ($mode)"
  mkdir -p "$dir" && tar -xzf "$out" -C "$dir"
  [ -f "$dir/$entry" ] && [ -f "$dir/package.json" ] || fail_with "entrypoint or package.json missing ($mode)"
  [ -d "$dir/node_modules/@ws/greet" ] && [ -d "$dir/node_modules/is-number" ] || fail_with "production dependencies missing ($mode)"
  [ ! -e "$dir/node_modules/left-pad" ] || fail_with "devDependency shipped ($mode)"
  [ ! -e "$dir/pnpm-workspace.yaml" ] && [ ! -e "$dir/packages" ] || fail_with "the workspace root was shipped ($mode)"
  no_escaping_symlinks "$dir" || fail_with "escaping symlink ($mode)"
  # Run it from another path: nothing may point back to the build dir.
  mv "$dir" "$dir-moved"
  got=$(cd "$dir-moved" && node "$entry")
  [ "$got" = "hello x patched-ok" ] || fail_with "the app printed '$got' ($mode)"
  if [ "$mode" = build ]; then
    tar -tzf "$out" | grep -qx "dist/main.js" || fail_with "dist not shipped despite apps/api/.gitignore"
    tar -tzf "$out" | grep -qx "ecosystem.config.cjs" || fail_with "ecosystem not shipped"
    ! tar -tzf "$out" | grep -q "^src/" || fail_with "sources shipped in build mode"
  fi
  echo "  pnpm $mode: workspace:* + patch, dist despite .gitignore, no devDependencies, no escaping symlink, pnpm -v = $PNPM_VERSION: PASS"
done

# ── pnpm: each broken lockfile or patch fails before the tarball, with pnpm's message ──
# case_ws NAME: the fixture with one fault, committed. Each fault is introduced after the lockfile.
case_ws() {
  make_ws /tmp/c
  case "$1" in
    outdated-lockfile)                         # a package.json changed after the lockfile
      sed -i 's/"is-number": "7.0.0"/"is-number": "7.0.0", "is-odd": "3.0.1"/' apps/api/package.json ;;
    patch-not-in-lockfile)                     # the patch is declared after the lockfile was written
      sed -i '/patchedDependencies/,$d' pnpm-workspace.yaml; "$HP" install --lockfile-only >/dev/null 2>&1
      printf 'patchedDependencies:\n  is-number@7.0.0: patches/is-number@7.0.0.patch\n' >> pnpm-workspace.yaml ;;
    patch-edited)                              # the patch file changed after the lockfile
      echo '+module.exports.extra = 1;' >> patches/is-number@7.0.0.patch ;;
    patch-does-not-apply)                      # the context no longer matches; lockfile up to date
      sed -i 's/^   return false;$/   return nothing;/' patches/is-number@7.0.0.patch
      "$HP" install --lockfile-only >/dev/null 2>&1 ;;
    patch-matches-nothing)                     # a patch for a package the workspace does not have
      cp patches/is-number@7.0.0.patch patches/is-odd@3.0.1.patch
      printf '  is-odd@3.0.1: patches/is-odd@3.0.1.patch\n' >> pnpm-workspace.yaml ;;
  esac
  commit_ws /tmp/c /tmp/c.tar
}

for fault in outdated-lockfile patch-not-in-lockfile patch-edited patch-does-not-apply patch-matches-nothing; do
  case_ws "$fault"
  for mode in build source; do
    if [ "$mode" = build ]; then entry=dist/main.js; else entry=src/main.js; fi
    rm -f /tmp/c.tar.gz
    run_build /tmp/c.tar "$entry" /tmp/c.tar.gz "$mode" "pnpm@$PNPM_VERSION" apps/api
    [ "$RC" -eq 14 ] || fail_with "$fault/$mode: expected the frozen install to fail (exit 14), got $RC"
    [ ! -e /tmp/c.tar.gz ] || fail_with "$fault/$mode: a tarball was written"
    code=$(echo "$OUT" | grep -o 'ERR_PNPM_[A-Z_]*' | head -1)
    [ -n "$code" ] || fail_with "$fault/$mode: pnpm's message is not in the output"
    echo "  pnpm $fault ($mode): exit 14, no tarball, $code: PASS"
  done
done
EOF
)
docker run --rm -e PNPM_VERSION="$PNPM_VERSION" -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -c "$PM_SCRIPT"
echo "ALL BUILD-PACKAGE CONTAINER TESTS PASSED"
