#!/usr/bin/env bash
# ADR 0003 (build:false), ADR 0031 (build:true), ADR 0034 (pnpm) — Behavioral test of Build-NodeApiPackage.sh in a clean
# Linux container (Docker). Proves the packaging logic:
#   - builds production node_modules in an EPHEMERAL dir (mktemp), never touching
#     the source working tree (no devDependency wipe, no node_modules left behind);
#   - honours --omit=dev (devDependencies absent from the package);
#   - packages the versioned source + node_modules into the output tarball, without the clone's .git;
#   - rejects an entrypoint that is not part of the source (exit 3);
#   - does not inspect native modules: a *.node for another platform is packaged as is (ADR 0031);
#   - build mode ships a versioned ecosystem.config.cjs;
#   - issue #221: the temp dir is a shallow git clone of HEAD, so a build that calls git works
#     (git status --porcelain is empty, git archive HEAD -- . from the component dir of a monorepo,
#     git rev-parse HEAD is the project's commit), uncommitted and untracked files do not reach the
#     artifact, the project folder and its .git are unchanged, and the temp dir is removed, also when
#     the build fails;
#   - no git in the build environment: a clear error (exit 16);
#   - build:false keeps the line endings git archive gave (eol=crlf gives CRLF, a global
#     core.eol=crlf is ignored); an inherited GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE/GIT_CONFIG_* does
#     not reach the clone; a failing clone step exits 17 with an ERROR line;
#   - npm (ADR 0034): the tarball's file list is the one from before pnpm support; PM and MODE are
#     required and validated (exit 2);
#   - pnpm (ADR 0034), in build and source modes: a workspace with a root lockfile and a patch, the
#     API in apps/api depending on an internal package through workspace:*; the package ships dist
#     despite the package's own .gitignore, has no devDependencies and no symlink that leaves it,
#     and runs with the internal package and the patched code; the build log shows pnpm -v; and the
#     build of the component runs in the clone (git rev-parse --show-prefix is apps/api, #221);
#   - pnpm: an outdated lockfile and four patch faults each fail at the frozen install (exit 14),
#     with no tarball and pnpm's ERR_PNPM_* message, in both modes.
#
# export_head stands in for Export-GitHeadPack (PowerShell): it reads the project repo and writes the
# pack of HEAD and its refs, the inputs the cmdlet passes to the script.
#
# Usage: bash BuildNodeApiPackage.container.test.sh [path-to-Private/scripts]
#        TEST_CONTAINER_NAME=<name> names the container (removed at the end either way).
# Requires: docker. Downloads node packages and pnpm from the npm registry.
set -euo pipefail

SCRIPTS_DIR="${1:-$(cd "$(dirname "$0")/../Private/scripts" && pwd)}"
IMG="node:22-bookworm-slim"
NAME="${TEST_CONTAINER_NAME:-build-nodeapi-package-test}"
echo "Scripts dir: $SCRIPTS_DIR"

docker run --rm --name "$NAME" -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -euo pipefail -c '
  command -v git >/dev/null 2>&1 || { apt-get update -qq >/dev/null && apt-get install -y -qq git >/dev/null; }
  git config --global user.email t@t.io; git config --global user.name t; git config --global init.defaultBranch main

  # What Export-GitHeadPack does: the pack of the HEAD commit (its whole tree, no history, plus the
  # tags on HEAD) and the refs (HEAD first, its branch, the tags). Prints the component dir.
  export_head() {
    local dir="$1" base="$2" sha prefix branch id
    sha=$(git -C "$dir" rev-parse HEAD)
    prefix=$(git -C "$dir" rev-parse --show-prefix); prefix="${prefix%/}"; [ -n "$prefix" ] || prefix=.
    {
      echo "$sha HEAD"
      if branch=$(git -C "$dir" symbolic-ref -q HEAD); then echo "$sha $branch"; fi
      git -C "$dir" for-each-ref --points-at "$sha" --format="%(objectname) %(refname)" refs/tags
    } > "$base.refs"
    git -C "$dir" rev-list --objects --no-object-names --no-walk "$sha" \
        $(git -C "$dir" for-each-ref --points-at "$sha" --format="%(objectname)" refs/tags) |
      git -C "$dir" pack-objects -q --stdout > "$base.pack"
    echo "$prefix"
  }

  # Every file of a folder (its .git included) with its hash, plus what git says of the repo.
  repo_state() {
    (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum)
    git -C "$1" count-objects -v; git -C "$1" for-each-ref; git -C "$1" status --porcelain
  }

  build_dir_of() { sed -n "s/^Build dir: \(\/[^ ]*\).*/\1/p" <<<"$1" | head -1; }

  # ── Fake SOURCE project: a prod dep (is-number) and a dev dep (left-pad) ──
  PROJ=/tmp/proj
  mkdir -p "$PROJ"; cd "$PROJ"
  cat > package.json <<EOF
{
  "name": "demo-api",
  "version": "1.0.0",
  "scripts": { "postinstall": "node gen.js" },
  "dependencies": { "is-number": "7.0.0" },
  "devDependencies": { "left-pad": "1.3.0" }
}
EOF
  cat > server.js <<EOF
const http = require("http");
http.createServer((_, r) => r.end("ok")).listen(process.env.PORT || 8080);
EOF
  echo "require(\"fs\").writeFileSync(\"generated.txt\", \"from postinstall\");" > gen.js
  # git archive leaves export-ignore files out of the build:false package (ADR 0031).
  echo "internal.md export-ignore" > .gitattributes
  echo "not for the server" > internal.md
  # Generate the lockfile npm ci requires, then drop node_modules so the source
  # tree mirrors a real repo (node_modules gitignored, only the lock tracked).
  npm install --silent >/dev/null 2>&1
  rm -rf node_modules generated.txt
  git init -q && git add -A && git commit -qm init
  comp=$(export_head "$PROJ" /tmp/src)

  # ── Run the packaging script ──
  bash /scripts/Build-NodeApiPackage.sh /tmp/src.pack /tmp/src.refs server.js /tmp/out.tar.gz source npm "$comp"

  # ── Assertions ──
  test -f /tmp/out.tar.gz                                   # tarball produced
  test ! -e "$PROJ/node_modules"                            # source tree NOT mutated (ephemeral build)

  mkdir -p /tmp/unpack && tar -xzf /tmp/out.tar.gz -C /tmp/unpack
  test -f /tmp/unpack/server.js                             # source entrypoint packaged
  test -f /tmp/unpack/package.json                          # manifest packaged
  test -d /tmp/unpack/node_modules/is-number               # prod dependency present
  test ! -e /tmp/unpack/node_modules/left-pad              # dev dependency omitted (--omit=dev)
  test ! -e /tmp/unpack/.git                                # the clone of HEAD is not shipped
  test ! -e /tmp/unpack/internal.md && test -f /tmp/unpack/.gitattributes   # export-ignore, as git archive
  test "$(cat /tmp/unpack/generated.txt)" = "from postinstall"            # what npm generated ships
  echo "  build + omit-dev + working-tree-intact + no .git + export-ignore: PASS"

  # ── Entrypoint validation: a non-versioned entrypoint must fail (exit 3) ──
  set +e
  bash /scripts/Build-NodeApiPackage.sh /tmp/src.pack /tmp/src.refs does-not-exist.js /tmp/out2.tar.gz source npm . >/dev/null 2>&1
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
  export_head "$NOLOCK" /tmp/nolock >/dev/null
  set +e
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/nolock.pack /tmp/nolock.refs server.js /tmp/out3.tar.gz source npm . 2>&1)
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
  export_head "$BPROJ" /tmp/bsrc >/dev/null
  bash /scripts/Build-NodeApiPackage.sh /tmp/bsrc.pack /tmp/bsrc.refs dist/main.js /tmp/bout.tar.gz build npm .
  test ! -e "$BPROJ/node_modules" && test ! -e "$BPROJ/dist"  # source tree NOT mutated
  mkdir -p /tmp/bunpack && tar -xzf /tmp/bout.tar.gz -C /tmp/bunpack
  test -f /tmp/bunpack/dist/main.js                         # compiled entrypoint packaged
  test -f /tmp/bunpack/package.json
  test -d /tmp/bunpack/node_modules/is-number               # prod dependency present
  test ! -e /tmp/bunpack/node_modules/left-pad              # dev dependency omitted after the build
  test ! -e /tmp/bunpack/src && test ! -e /tmp/bunpack/build.js  # sources are not shipped
  test ! -e /tmp/bunpack/.git
  echo "  build mode (npm ci + build + omit-dev): PASS"

  # ── build mode: a build that does not produce the entrypoint fails (exit 6) ──
  set +e
  bash /scripts/Build-NodeApiPackage.sh /tmp/bsrc.pack /tmp/bsrc.refs dist/server.js /tmp/bout2.tar.gz build npm . >/dev/null 2>&1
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
  git init -q && git add -A && git commit -qm init && export_head /tmp/peproj /tmp/pesrc >/dev/null
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/pesrc.pack /tmp/pesrc.refs server.js /tmp/peout.tar.gz source npm . 2>&1) || { echo "$msg"; exit 1; }
  tar -tzf /tmp/peout.tar.gz | grep -q "node_modules/pe-native/build/Release/addon.node" || { echo "$msg"; exit 1; }
  if echo "$msg" | grep -q "ELF"; then echo "$msg"; exit 1; fi
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/pesrc.pack /tmp/pesrc.refs dist/main.js /tmp/peoutb.tar.gz build npm . 2>&1) || { echo "$msg"; exit 1; }
  tar -tzf /tmp/peoutb.tar.gz | grep -qx "ecosystem.config.cjs"   # build mode ships ecosystem.config.cjs too
  echo "  native modules not inspected (source and build) + ecosystem.config.cjs: PASS"

  # ── issue #221: a build that calls git, in a monorepo component, from a clone of HEAD ──
  MONO=/tmp/mono
  mkdir -p "$MONO/code/api/src" "$MONO/code/api/scripts" "$MONO/code/db"; cd "$MONO"
  echo monorepo > README.md
  echo "select 1;" > code/db/schema.sql
  cd code/api
  echo "{\"name\":\"git-build\",\"version\":\"3.1.0\",\"scripts\":{\"build\":\"node scripts/build.js\"},\"dependencies\":{\"is-number\":\"7.0.0\"}}" > package.json
  printf "node_modules/\ndist/\n" > .gitignore
  printf "*.cmd text eol=crlf\n*.txt text\n" > .gitattributes
  printf "@echo off\necho run\n" > run.cmd
  printf "line one\nline two\n" > notes.txt
  echo "module.exports = \"committed\";" > src/app.js
  cat > scripts/build.js <<EOF
const { execSync } = require("child_process");
const fs = require("fs");
const git = (args) => execSync("git " + args, { encoding: "utf8" }).trim();
const dirty = git("status --porcelain") + git("status --porcelain --untracked-files=no -- .");
if (dirty) { console.error("dirty work tree:\n" + dirty); process.exit(1); }
fs.rmSync("dist", { recursive: true, force: true });
fs.mkdirSync("dist/app", { recursive: true });
execSync("git archive --format=tar HEAD -- . | tar -x -C dist/app");
fs.writeFileSync("dist/commit.txt", git("rev-parse --short HEAD") + "\n" + git("rev-parse HEAD") + "\n");
fs.writeFileSync("dist/branch.txt", git("rev-parse --abbrev-ref HEAD") + "\n");
fs.writeFileSync("dist/describe.txt", git("describe --tags --always") + "\n");
fs.writeFileSync("dist/main.js", "module.exports = 1;\n");
console.log("packaged " + git("rev-parse --short HEAD"));
EOF
  npm install --package-lock-only --silent >/dev/null 2>&1
  cd "$MONO"
  git init -q && git config core.abbrev 11 && git add -A && git commit -qm one
  echo "module.exports = \"committed v2\";" > code/api/src/app.js
  git commit -qam two && git tag -a v3.1.0 -m "release 3.1.0"
  # Work in progress the build must not see.
  echo "module.exports = \"UNCOMMITTED\";" > code/api/src/app.js
  echo untracked > code/api/untracked.txt
  echo untracked > code/api/src/untracked.js
  before=$(repo_state "$MONO")
  comp=$(export_head "$MONO/code/api" /tmp/mono)
  test "$comp" = code/api
  abbrev=$(git -C "$MONO" rev-parse --short HEAD | tr -d "\n" | wc -c)
  out=$(bash /scripts/Build-NodeApiPackage.sh /tmp/mono.pack /tmp/mono.refs dist/main.js /tmp/mono.tar.gz build npm "$comp" "$abbrev" 2>&1) || { echo "$out"; exit 1; }
  test "$(repo_state "$MONO")" = "$before"                  # project folder and .git unchanged
  bdir=$(build_dir_of "$out"); test -n "$bdir"; test ! -e "$bdir"   # temp dir removed
  rm -rf /tmp/munpack && mkdir -p /tmp/munpack && tar -xzf /tmp/mono.tar.gz -C /tmp/munpack
  test "$(cat /tmp/munpack/dist/commit.txt)" = "$(git -C "$MONO" rev-parse --short HEAD)
$(git -C "$MONO" rev-parse HEAD)"                              # the real HEAD sha
  test "$(cat /tmp/munpack/dist/branch.txt)" = main
  test "$(cat /tmp/munpack/dist/describe.txt)" = v3.1.0
  grep -q "committed v2" /tmp/munpack/dist/app/src/app.js    # git archive HEAD -- . : committed content
  test -f /tmp/munpack/dist/app/package.json
  test ! -e /tmp/munpack/dist/app/code && test ! -e /tmp/munpack/dist/app/README.md   # only the component
  if tar -tzf /tmp/mono.tar.gz | grep -q -e untracked -e "\.git/"; then echo "uncommitted files or .git shipped"; exit 1; fi
  echo "  #221 git status / git archive HEAD -- . / git rev-parse in a monorepo component: PASS"

  # build:false from the same component: its committed source and node_modules, nothing else.
  out=$(bash /scripts/Build-NodeApiPackage.sh /tmp/mono.pack /tmp/mono.refs src/app.js /tmp/monos.tar.gz source npm code/api "$abbrev" 2>&1) || { echo "$out"; exit 1; }
  rm -rf /tmp/sunpack && mkdir -p /tmp/sunpack && tar -xzf /tmp/monos.tar.gz -C /tmp/sunpack
  grep -q "committed v2" /tmp/sunpack/src/app.js && test -f /tmp/sunpack/scripts/build.js
  test -d /tmp/sunpack/node_modules/is-number
  test ! -e /tmp/sunpack/README.md && test ! -e /tmp/sunpack/code && test ! -e /tmp/sunpack/.git
  test ! -e /tmp/sunpack/untracked.txt && test ! -e /tmp/sunpack/src/untracked.js
  test "$(repo_state "$MONO")" = "$before"
  echo "  #221 build:false in a monorepo component: PASS"

  # build:false, byte for byte: eol=crlf gives CRLF (as the checkout and git archive HEAD:code/api
  # did), and a global core.eol=crlf does not turn the other text files to CRLF.
  git config --global core.eol crlf
  out=$(bash /scripts/Build-NodeApiPackage.sh /tmp/mono.pack /tmp/mono.refs src/app.js /tmp/monoe.tar.gz source npm code/api 2>&1) || { git config --global --unset core.eol; echo "$out"; exit 1; }
  git config --global --unset core.eol
  rm -rf /tmp/eunpack && mkdir -p /tmp/eunpack && tar -xzf /tmp/monoe.tar.gz -C /tmp/eunpack
  printf "@echo off\r\necho run\r\n" | cmp - /tmp/eunpack/run.cmd
  printf "line one\nline two\n" | cmp - /tmp/eunpack/notes.txt
  echo "  build:false line endings: eol=crlf gives CRLF, a global core.eol=crlf is ignored: PASS"

  # A git environment inherited from a hook (GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE, git -c) does
  # not reach the clone: the build works on the clone and the other repository stays as it was.
  rm -rf /tmp/other && mkdir -p /tmp/other && cd /tmp/other
  echo other > other.txt && git init -q && git add -A && git commit -qm other
  cd "$MONO"
  obefore=$(repo_state /tmp/other)
  out=$(GIT_DIR=/tmp/other/.git GIT_WORK_TREE=/tmp/other GIT_INDEX_FILE=/tmp/other/.git/index \
        GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.autocrlf GIT_CONFIG_VALUE_0=true \
        bash /scripts/Build-NodeApiPackage.sh /tmp/mono.pack /tmp/mono.refs dist/main.js /tmp/monog.tar.gz build npm code/api "$abbrev" 2>&1) || { echo "$out"; exit 1; }
  test "$(repo_state /tmp/other)" = "$obefore" || { echo "the inherited GIT_DIR repository changed"; exit 1; }
  test ! -e /tmp/other/.git/shallow
  rm -rf /tmp/gunpack && mkdir -p /tmp/gunpack && tar -xzf /tmp/monog.tar.gz -C /tmp/gunpack
  test "$(sed -n 2p /tmp/gunpack/dist/commit.txt)" = "$(git -C "$MONO" rev-parse HEAD)"
  printf "@echo off\r\necho run\r\n" | cmp - /tmp/gunpack/dist/app/run.cmd
  echo "  inherited GIT_DIR / GIT_WORK_TREE / GIT_INDEX_FILE / GIT_CONFIG_*: the clone is used, the other repo unchanged: PASS"

  # A step of the clone that fails says so (exit 17 and an ERROR line), with no tarball.
  { cat /tmp/mono.refs; echo "1111111111111111111111111111111111111111 refs/tags/missing"; } > /tmp/bad.refs
  set +e
  msg=$(bash /scripts/Build-NodeApiPackage.sh /tmp/mono.pack /tmp/bad.refs dist/main.js /tmp/monob.tar.gz build npm code/api 2>&1)
  rc=$?
  set -e
  test "$rc" -eq 17 || { echo "$msg"; exit 1; }
  echo "$msg" | grep -q "^ERROR: could not create the ref refs/tags/missing" || { echo "$msg"; exit 1; }
  test ! -e /tmp/monob.tar.gz
  echo "  a failing clone step: exit 17 with an ERROR line: PASS"

  # A worktree on a detached HEAD: that commit, no branch, the main repo and the worktree unchanged.
  test "$(sed -n 1p /tmp/munpack/dist/commit.txt | wc -c)" -eq 12  # same short sha as the project (core.abbrev 11)
  git -C "$MONO" worktree add -q --detach /tmp/monowt HEAD~1
  before=$(repo_state "$MONO"); wtbefore=$(repo_state /tmp/monowt)
  comp=$(export_head /tmp/monowt/code/api /tmp/monowt)
  out=$(bash /scripts/Build-NodeApiPackage.sh /tmp/monowt.pack /tmp/monowt.refs dist/main.js /tmp/monowt.tar.gz build npm "$comp" "$abbrev" 2>&1) || { echo "$out"; exit 1; }
  test "$(repo_state "$MONO")" = "$before" && test "$(repo_state /tmp/monowt)" = "$wtbefore"
  rm -rf /tmp/wunpack && mkdir -p /tmp/wunpack && tar -xzf /tmp/monowt.tar.gz -C /tmp/wunpack
  test "$(sed -n 2p /tmp/wunpack/dist/commit.txt)" = "$(git -C /tmp/monowt rev-parse HEAD)"
  test "$(cat /tmp/wunpack/dist/branch.txt)" = HEAD
  grep -q "\"committed\"" /tmp/wunpack/dist/app/src/app.js
  echo "  #221 worktree with a detached HEAD: PASS"

  # A failing build still removes the temp dir and leaves no tarball.
  set +e
  out=$(bash /scripts/Build-NodeApiPackage.sh /tmp/mono.pack /tmp/mono.refs dist/other.js /tmp/mono2.tar.gz build npm code/api 2>&1)
  rc=$?
  set -e
  test "$rc" -eq 6 && test ! -e /tmp/mono2.tar.gz
  bdir=$(build_dir_of "$out"); test -n "$bdir"; test ! -e "$bdir"
  echo "  #221 temp dir removed when the build fails: PASS"

  # No git in the build environment: a clear error before npm (exit 16).
  mkdir -p /tmp/nogit && for t in mktemp rm; do ln -sf "$(command -v $t)" /tmp/nogit/$t; done
  set +e
  msg=$(PATH=/tmp/nogit /bin/bash /scripts/Build-NodeApiPackage.sh /tmp/mono.pack /tmp/mono.refs dist/main.js /tmp/mono3.tar.gz build npm code/api 2>&1)
  rc=$?
  set -e
  test "$rc" -eq 16 || { echo "$msg"; exit 1; }
  echo "$msg" | grep -q "git is not installed"
  echo "  no git in the build environment (exit 16): PASS"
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

# export_head DIR BASE: what Export-GitHeadPack does (see the first section): BASE.pack, BASE.refs.
export_head() {
  local dir="$1" base="$2" sha branch id
  sha=$(git -C "$dir" rev-parse HEAD)
  {
    echo "$sha HEAD"
    if branch=$(git -C "$dir" symbolic-ref -q HEAD); then echo "$sha $branch"; fi
    git -C "$dir" for-each-ref --points-at "$sha" --format="%(objectname) %(refname)" refs/tags
  } > "$base.refs"
  id=$(git -C "$dir" rev-list --objects --no-object-names --no-walk "$sha" | git -C "$dir" pack-objects -q "$base")
  mv "$base-$id.pack" "$base.pack"; rm -f "$base-$id.idx"
}

# Runs the script; leaves its output in $OUT and its exit code in $RC.
run_build() { set +e; OUT=$(bash "$BUILD" "$@" 2>&1); RC=$?; set -e; }
fail_with() { echo "FAIL: $1"; echo "$OUT"; exit 1; }

# ── npm: the tarball's file list is the one from before ADR 0034 ──
# Captured with the script of origin/main (11.0.0) on this same fixture; unchanged by the clone (#221). Local file: tarballs keep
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
git init -q && git add -A && git commit -qm init && export_head /tmp/gold /tmp/gold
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
run_build /tmp/gold.pack /tmp/gold.refs server.js /tmp/gs.tar.gz source npm .
[ "$RC" -eq 0 ] || fail_with "npm source build"
[ "$(tar -tzf /tmp/gs.tar.gz | LC_ALL=C sort)" = "$GOLD_SOURCE" ] || fail_with "npm source file list changed"
run_build /tmp/gold.pack /tmp/gold.refs dist/main.js /tmp/gb.tar.gz build npm .
[ "$RC" -eq 0 ] || fail_with "npm build"
[ "$(tar -tzf /tmp/gb.tar.gz | LC_ALL=C sort)" = "$GOLD_BUILD" ] || fail_with "npm build file list changed"
echo "  npm: same tarball file lists as before ADR 0034 (source and build): PASS"

# ── Arguments: nothing is guessed ──
run_build /tmp/gold.pack /tmp/gold.refs server.js /tmp/ga.tar.gz source
[ "$RC" -ne 0 ] && [ ! -e /tmp/ga.tar.gz ] || fail_with "missing PM accepted"
run_build /tmp/gold.pack /tmp/gold.refs server.js /tmp/ga.tar.gz source yarn@4.1.0 .
[ "$RC" -eq 2 ] && [ ! -e /tmp/ga.tar.gz ] || fail_with "yarn accepted"
run_build /tmp/gold.pack /tmp/gold.refs server.js /tmp/ga.tar.gz source pnpm@latest .
[ "$RC" -eq 2 ] && [ ! -e /tmp/ga.tar.gz ] || fail_with "pnpm@latest accepted"
run_build /tmp/gold.pack /tmp/gold.refs server.js /tmp/ga.tar.gz deploy npm .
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
const prefix = require("child_process").execSync("git rev-parse --show-prefix").toString().trim();
if (prefix !== "apps/api/") throw new Error("git prefix: " + prefix);
fs.mkdirSync("dist", { recursive: true });
fs.copyFileSync("src/main.js", "dist/main.js");
JS
  echo 'module.exports = { apps: [] };' > apps/api/ecosystem.config.cjs
  printf '*.cmd text eol=crlf\n' > apps/api/.gitattributes
  printf '@echo off\necho run\n' > apps/api/run.cmd
  printf 'dist/\nnode_modules/\n' > apps/api/.gitignore      # the package's own .gitignore lists dist
  echo 'node_modules/' > .gitignore
  "$HP" install --lockfile-only >/dev/null 2>&1
}
commit_ws() { cd "$1"; rm -rf .git; git init -q && git add -A && git commit -qm ws && export_head "$1" "$2"; }

make_ws /tmp/ws && commit_ws /tmp/ws /tmp/ws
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
  run_build /tmp/ws.pack /tmp/ws.refs "$entry" "$out" "$mode" "pnpm@$PNPM_VERSION" apps/api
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
  if [ "$mode" = source ]; then
    printf '@echo off\r\necho run\r\n' | cmp - "$dir-moved/run.cmd" || fail_with "eol=crlf lost in the source package"
  fi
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
  commit_ws /tmp/c /tmp/c
}

for fault in outdated-lockfile patch-not-in-lockfile patch-edited patch-does-not-apply patch-matches-nothing; do
  case_ws "$fault"
  for mode in build source; do
    if [ "$mode" = build ]; then entry=dist/main.js; else entry=src/main.js; fi
    rm -f /tmp/c.tar.gz
    run_build /tmp/c.pack /tmp/c.refs "$entry" /tmp/c.tar.gz "$mode" "pnpm@$PNPM_VERSION" apps/api
    [ "$RC" -eq 14 ] || fail_with "$fault/$mode: expected the frozen install to fail (exit 14), got $RC"
    [ ! -e /tmp/c.tar.gz ] || fail_with "$fault/$mode: a tarball was written"
    code=$(echo "$OUT" | grep -o 'ERR_PNPM_[A-Z_]*' | head -1)
    [ -n "$code" ] || fail_with "$fault/$mode: pnpm's message is not in the output"
    echo "  pnpm $fault ($mode): exit 14, no tarball, $code: PASS"
  done
done
EOF
)
docker run --rm --name "$NAME-pm" -e PNPM_VERSION="$PNPM_VERSION" -v "$SCRIPTS_DIR:/scripts:ro" "$IMG" bash -c "$PM_SCRIPT"
echo "ALL BUILD-PACKAGE CONTAINER TESTS PASSED"
