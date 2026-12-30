#!/usr/bin/env bash
# ADR 0003 (build:false), ADR 0031 (build:true) — Behavioral test of Build-NodeApiPackage.sh in a clean
# Linux container (Docker). Proves the packaging logic:
#   - builds production node_modules in an EPHEMERAL dir (mktemp), never touching
#     the source working tree (no devDependency wipe, no node_modules left behind);
#   - honours --omit=dev (devDependencies absent from the package);
#   - packages the versioned source + node_modules into the output tarball;
#   - rejects an entrypoint that is not part of the source (exit 3);
#   - refuses to build with a node whose major is not the server's (exit 9).
#
# Usage: bash BuildNodeApiPackage.container.test.sh [path-to-Private/scripts]
# Requires: docker.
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
  bash -s -- /tmp/src.tar server.js /tmp/out.tar.gz < /scripts/Build-NodeApiPackage.sh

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
  bash -s -- /tmp/src.tar does-not-exist.js /tmp/out2.tar.gz < /scripts/Build-NodeApiPackage.sh >/dev/null 2>&1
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
  msg=$(bash -s -- /tmp/nolock.tar server.js /tmp/out3.tar.gz < /scripts/Build-NodeApiPackage.sh 2>&1)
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
  bash /scripts/Build-NodeApiPackage.sh /tmp/bsrc.tar dist/main.js /tmp/bout.tar.gz build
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
  bash /scripts/Build-NodeApiPackage.sh /tmp/bsrc.tar dist/server.js /tmp/bout2.tar.gz build >/dev/null 2>&1
  rc=$?
  set -e
  test "$rc" -eq 6 && test ! -e /tmp/bout2.tar.gz
  echo "  build mode entrypoint validation (exit 6): PASS"

  # ── a *.node that is not ELF fails (exit 7); one under prebuilds/win32-x64 does not ──
  rm -rf /tmp/peproj && mkdir -p /tmp/peproj/vendor/pkg/build/Release && cd /tmp/peproj
  printf "MZ\x90\x00windows" > vendor/pkg/build/Release/addon.node
  echo "{\"name\":\"pe-native\",\"version\":\"1.0.0\"}" > vendor/pkg/package.json
  echo "{\"name\":\"peproj\",\"version\":\"1.0.0\",\"dependencies\":{\"pe-native\":\"file:vendor/pkg\"}}" > package.json
  echo "module.exports = 1;" > server.js
  npm install --silent >/dev/null 2>&1 && rm -rf node_modules
  git init -q && git add -A && git commit -qm init
  git archive --format=tar -o /tmp/pesrc.tar HEAD
  set +e
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/pesrc.tar server.js /tmp/peout.tar.gz source 2>&1)
  rc=$?
  set -e
  echo "$msg" | grep -q "addon.node (PE, a Windows binary)" # names the file and its format
  test "$rc" -eq 7 && test ! -e /tmp/peout.tar.gz
  echo "  ELF validation (exit 7): PASS"
  if echo "$msg" | grep -q "committed binary"; then echo "FAIL: message assumes a committed binary"; exit 1; fi
  # A package with only a prebuild for another platform: nothing Linux can load (exit 7).
  mkdir -p vendor/pkg/prebuilds/win32-x64 && git mv vendor/pkg/build/Release/addon.node vendor/pkg/prebuilds/win32-x64/addon.node
  npm install --silent >/dev/null 2>&1 && rm -rf node_modules
  git add -A && git commit -qm prebuild && git archive --format=tar -o /tmp/pesrc2.tar HEAD
  set +e
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/pesrc2.tar server.js /tmp/peout2.tar.gz source 2>&1)
  rc=$?
  set -e
  { test "$rc" -eq 7 && test ! -e /tmp/peout2.tar.gz; } || { echo "rc=$rc"; echo "$msg"; exit 1; }
  # names the package without a Linux binary (npm links file: deps, so it is found at vendor/pkg)
  echo "$msg" | grep -q "only for other platforms" || { echo "$msg"; exit 1; }
  echo "$msg" | grep -q "vendor/pkg: prebuilds/win32-x64/addon.node (PE" || { echo "$msg"; exit 1; }
  echo "  package with only other-platform binaries (exit 7): PASS"
  # Same package plus a Linux ELF: the win32 prebuild is ignored.
  mkdir -p vendor/pkg/prebuilds/linux-x64 && printf "\x7fELF\x02\x01\x01\x00linux" > vendor/pkg/prebuilds/linux-x64/addon.node
  npm install --silent >/dev/null 2>&1 && rm -rf node_modules
  git add -A && git commit -qm linux && git archive --format=tar -o /tmp/pesrc3.tar HEAD
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/pesrc3.tar server.js /tmp/peout3.tar.gz source)
  echo "$msg" | grep -q "1 ELF, 1 prebuilt for other platforms (ignored)"
  test -f /tmp/peout3.tar.gz
  echo "  prebuild for another platform ignored: PASS"

  # ── oracledb 6.10.0 layout: every platform in build/Release, platform in the FILE name ──
  # A packed tarball (not a file: folder, which npm links): node_modules/oracledb is a real copy.
  rm -rf /tmp/orapkg /tmp/oraproj && mkdir -p /tmp/orapkg/build/Release /tmp/oraproj/vendor
  R=/tmp/orapkg/build/Release
  printf "\xcf\xfa\xed\xfemacho" > $R/oracledb-6.10.0-darwin-arm64.node
  printf "\xcf\xfa\xed\xfemacho" > $R/oracledb-6.10.0-darwin-x64.node
  printf "\x7fELF\x02\x01\x01\x00arm" > $R/oracledb-6.10.0-linux-arm64.node
  printf "\x7fELF\x02\x01\x01\x00x64" > $R/oracledb-6.10.0-linux-x64.node
  printf "MZ\x90\x00windows" > $R/oracledb-6.10.0-win32-x64.node
  echo "{\"name\":\"oracledb\",\"version\":\"6.10.0\"}" > /tmp/orapkg/package.json
  (cd /tmp/orapkg && npm pack --silent >/dev/null 2>&1) && mv /tmp/orapkg/oracledb-6.10.0.tgz /tmp/oraproj/vendor/
  cd /tmp/oraproj
  echo "{\"name\":\"oraproj\",\"version\":\"1.0.0\",\"scripts\":{\"build\":\"node build.js\"},\"dependencies\":{\"oracledb\":\"file:vendor/oracledb-6.10.0.tgz\"}}" > package.json
  echo "module.exports = 1;" > server.js
  printf "require(\"fs\").mkdirSync(\"dist\",{recursive:true});require(\"fs\").writeFileSync(\"dist/main.js\",\"1\");\n" > build.js
  echo "module.exports = { apps: [] };" > ecosystem.config.cjs
  npm install --silent >/dev/null 2>&1 && rm -rf node_modules
  git init -q && git add -A && git commit -qm init && git archive --format=tar -o /tmp/orasrc.tar HEAD
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/orasrc.tar server.js /tmp/oraout.tar.gz source 2>&1) || { echo "$msg"; exit 1; }
  echo "$msg" | grep -q "2 ELF, 3 prebuilt for other platforms (ignored)" || { echo "$msg"; exit 1; }
  test -f /tmp/oraout.tar.gz
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/orasrc.tar dist/main.js /tmp/oraoutb.tar.gz build 2>&1) || { echo "$msg"; exit 1; }
  echo "$msg" | grep -q "2 ELF, 3 prebuilt for other platforms (ignored)" || { echo "$msg"; exit 1; }
  tar -tzf /tmp/oraoutb.tar.gz | grep -qx "ecosystem.config.cjs"   # build mode ships ecosystem.config.cjs too
  echo "  oracledb layout (source and build) + ecosystem.config.cjs: PASS"

  # ── EXPECT_NODE_MAJOR ($5): the node that compiles must be the server major (exit 9) ──
  MAJOR=$(node -v | sed "s/^v//; s/\..*//")
  set +e
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/bsrc.tar dist/main.js /tmp/bout9.tar.gz build $((MAJOR + 1)) 2>&1)
  rc=$?
  set -e
  test "$rc" -eq 9 && test ! -e /tmp/bout9.tar.gz
  echo "$msg" | grep -q "runs Node $MAJOR .* the server runs Node $((MAJOR + 1))"
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/bsrc.tar dist/main.js /tmp/bout9.tar.gz build "$MAJOR")
  test -f /tmp/bout9.tar.gz
  echo "  node major check (exit 9): PASS"
'
echo "ALL BUILD-PACKAGE CONTAINER TESTS PASSED"
