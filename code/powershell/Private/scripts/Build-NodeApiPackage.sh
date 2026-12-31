#!/usr/bin/env bash
# Build-NodeApiPackage.sh (ADR 0003, ADR 0031, ADR 0034)
# Builds the deploy package of a Node API from a commit, in an EPHEMERAL Linux temp dir
# (mktemp -d). It never touches the developer's project folder, and never runs npm or pnpm over
# drvfs (/mnt/c) when invoked from WSL on a Windows host: native modules (*.node) are compiled for
# Linux.
#
# The temp dir is a shallow git clone of the commit (issue #221), not a bare copy of its files:
# a build that calls git (git status --porcelain, git archive HEAD -- ., git rev-parse HEAD,
# git describe) works as in the project folder. The clone is made here, with this machine's git,
# from SRC_PACK and SRC_REFS (Export-GitHeadPack): the project repo is never read from Linux, and
# nothing is written to it.
#
# Positional args (all required but ABBREV: the module resolves them, the script does not guess):
#   $1 = SRC_PACK     git pack with the HEAD commit, its whole tree and the tags on HEAD (no history)
#   $2 = SRC_REFS     refs, one '<sha> <ref>' per line: '<sha> HEAD' first, then the branch of
#                     HEAD (none if detached) and the tags pointing at HEAD
#   $3 = ENTRYPOINT   entrypoint path relative to the component (dist/main.js, server.js)
#   $4 = OUT_TARBALL  output .tar.gz path
#   $5 = MODE         source (runtime.build: false) | build (runtime.build: true)
#   $6 = PM           npm | pnpm@X.Y.Z (the packageManager field, Resolve-NodeApiPackageManager)
#   $7 = COMPONENT    the component folder relative to the repository root ('.' for the root):
#                     every command runs there, so relative pathspecs behave as in the project
#   $8 = ABBREV       optional: length of git rev-parse --short HEAD in the project repo; set as
#                     the clone's core.abbrev, so the build gets the same short sha as the release
#                     (with few objects git would abbreviate to fewer characters)
#
# Three stages, one function each:
#   prepare_tree       clone the commit into the temp dir; check the entrypoint (source) and,
#                      with npm, the lockfile
#   install_and_build  npm   source: npm ci --omit=dev
#                            build:  npm ci (with devDependencies) + npm run build + npm ci --omit=dev
#                      pnpm  npm install --prefix <tmp>/pm pnpm@X.Y.Z, then in the component:
#                            pnpm install --frozen-lockfile (both modes) [+ pnpm run build]
#                            + pnpm --filter . deploy --prod --config.force-legacy-deploy=false <tmp>/prod;
#                            the component's node_modules is replaced by the deploy folder's
#   package_release    check the entrypoint; write the tarball from the component folder (with
#                      build:false, the source as git archive gives it: no .git, no export-ignore)
#
# With pnpm, the frozen install runs in both modes because pnpm deploy alone does not compare
# patchedDependencies with the lockfile: a patch missing from the lockfile would ship unpatched,
# with exit code 0. pnpm's own messages are shown as they are.
#
# Native modules are not inspected: npm and pnpm compile them here, on Linux, and packages that
# ship prebuilds for several platforms pick theirs at runtime. If the app loads a wrong binary, its
# /health fails (ADR 0031).
#
# The only touch points outside the temp dir are reading SRC_PACK and SRC_REFS, writing
# OUT_TARBALL and the package manager's own cache or store in the build environment's home folder.
#
# Exit codes: 2 bad MODE or PM, or the component is not in the commit, 3 entrypoint not in the
# commit (source), 4 no node_modules, 5 no lockfile (npm), 6 the build did not produce the
# entrypoint, 8 the temp dir is not on a Linux filesystem, 9 node missing, 10 npm ci,
# 11 npm run build / pnpm run build, 12 npm ci --omit=dev, 13 installing pnpm,
# 14 pnpm install --frozen-lockfile, 15 pnpm deploy, 16 git missing, 17 the clone of the commit
# (or, with build:false, the archive of the component from it) failed.
set -euo pipefail

SRC_PACK="${1:?missing SRC_PACK}"
SRC_REFS="${2:?missing SRC_REFS}"
ENTRYPOINT="${3:?missing ENTRYPOINT}"
OUT_TARBALL="${4:?missing OUT_TARBALL}"
MODE="${5:?missing MODE}"
PM="${6:?missing PM}"
COMPONENT="${7:?missing COMPONENT}"
ABBREV="${8:-}"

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
SRC_DIR="$BUILD_DIR/src"      # the clone of the commit
APP_DIR="$SRC_DIR/$COMPONENT" # the component: every command runs here and the package comes from here
PM_DIR="$BUILD_DIR/pm"        # pnpm, installed for this build only
PROD_DIR="$BUILD_DIR/prod"    # pnpm deploy output: the production node_modules

# ── 1. prepare_tree ──────────────────────────────────────────────────────────
# A shallow clone of the commit, built by hand from the pack: git init, index the pack, the refs
# (the branch of HEAD, or a detached HEAD, and the tags on HEAD), .git/shallow (no history), and a
# checkout. No remote: nothing can fetch from, or push to, the project repo.
clone_commit() {
  local head_sha sha ref commit branch="" nl=$'\n'
  head_sha="$(awk '$2 == "HEAD" { print $1; exit }' "$SRC_REFS")"
  [ -n "$head_sha" ] || fail 17 "the refs file '$SRC_REFS' has no HEAD."

  # HEAD is set below; the initial branch name only avoids git's hint about it. A sha256 repo
  # needs git 2.29 or later here.
  if [ "${#head_sha}" -eq 64 ]; then
    git -c init.defaultBranch=build init -q --object-format=sha256 "$SRC_DIR" ||
      fail 17 "git init --object-format=sha256 failed: the repo uses sha256, which needs git 2.29 or later ($(git --version))."
  else
    git -c init.defaultBranch=build init -q "$SRC_DIR" || fail 17 "git init of the clone failed."
  fi
  cd "$SRC_DIR"
  # The checkout writes the files as committed: no CRLF from a global core.autocrlf or core.eol
  # (with .gitattributes still applying, eol=crlf included), and later git status agrees with it.
  git config core.autocrlf false && git config core.eol lf || fail 17 "git config of the clone failed."
  if [[ "$ABBREV" =~ ^[0-9]+$ ]] && [ "$ABBREV" -ge 4 ]; then
    git config core.abbrev "$ABBREV" || fail 17 "git config core.abbrev $ABBREV failed."
  fi
  git index-pack --stdin < "$SRC_PACK" >/dev/null || fail 17 "could not read the pack of HEAD ($SRC_PACK)."

  while read -r sha ref; do
    case "$ref" in
      HEAD|"") ;;
      refs/heads/*) branch="$ref"; git update-ref "$ref" "$sha" || fail 17 "could not create the ref $ref ($sha) in the clone." ;;
      refs/tags/*) git update-ref "$ref" "$sha" || fail 17 "could not create the ref $ref ($sha) in the clone." ;;
    esac
  done < "$SRC_REFS"
  if [ -n "$branch" ]; then
    git symbolic-ref HEAD "$branch" || fail 17 "could not point HEAD at $branch in the clone."
  else
    git update-ref --no-deref HEAD "$head_sha" || fail 17 "could not set a detached HEAD at $head_sha in the clone."
  fi
  # Only this commit is here: git sees its parents as cut off (a shallow clone), not as missing.
  commit="$(git cat-file commit "$head_sha")" || fail 17 "the pack does not hold the commit $head_sha."
  if grep -q '^parent ' <<<"${commit%%"$nl$nl"*}"; then
    echo "$head_sha" >> "$(git rev-parse --git-path shallow)" || fail 17 "could not write .git/shallow in the clone."
  fi

  # Git LFS files stay as their pointers: the LFS objects are not in the pack.
  GIT_LFS_SKIP_SMUDGE=1 git reset -q --hard "$head_sha" || fail 17 "the checkout of $head_sha failed."
  [ "$(git rev-parse HEAD)" = "$head_sha" ] || fail 17 "the clone is not at $head_sha."
  echo "Clone of $(git rev-parse --short HEAD) (shallow, with .git)${branch:+ on ${branch#refs/heads/}}"
}

# A git that called this script (a hook, git rebase --exec) leaves GIT_DIR, GIT_WORK_TREE,
# GIT_INDEX_FILE and the like in the environment: git here, and the build's own git commands,
# would then act on that repository instead of the clone. They are all dropped, together with
# the configuration passed down by git -c.
isolate_git_env() {
  local v
  # shellcheck disable=SC2046
  unset $(git rev-parse --local-env-vars 2>/dev/null) \
    GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
    GIT_COMMON_DIR GIT_NAMESPACE GIT_SHALLOW_FILE GIT_GRAFT_FILE GIT_IMPLICIT_WORK_TREE GIT_PREFIX \
    GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_NO_REPLACE_OBJECTS GIT_REPLACE_REF_BASE
  for v in $(compgen -e); do
    case "$v" in GIT_CONFIG_KEY_*|GIT_CONFIG_VALUE_*) unset "$v" ;; esac
  done
}

prepare_tree() {
  case "$BUILD_DIR" in
    /mnt/*) fail 8 "the temp dir '$BUILD_DIR' is on a Windows drive; set TMPDIR to a Linux path." ;;
  esac
  echo "Build dir: $BUILD_DIR (Linux filesystem, removed at the end)"

  command -v git >/dev/null 2>&1 ||
    fail 16 "git is not installed in the build environment: the build runs in a git clone of HEAD." \
            "      Install git there (on Ubuntu or Debian: sudo apt-get install git)."
  isolate_git_env
  clone_commit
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
# build:false ships the source as git archive gave it before the clone (#221), and the clone's
# .git is not there. The archive is the same one as before for each package manager:
#   npm   the component's tree (git archive HEAD:<component>): its own .gitattributes apply, the
#         ones above it do not, and export-subst is not expanded (a tree has no commit);
#   pnpm  the whole repository (git archive HEAD), and from it the component folder: every
#         .gitattributes applies, export-subst included.
# Run from the clone's root: git archive HEAD -- . from the component folder skips eol=crlf.
# What the install left untracked in the component folder (node_modules, generated files) is
# moved in next to it. A tracked file that an install script changed ships as committed.
stage_source() {
  local stage="$BUILD_DIR/package" path depth
  mkdir "$stage"
  if [ "$COMPONENT" = . ]; then
    git -C "$SRC_DIR" archive --format=tar HEAD | tar -xf - -C "$stage" ||
      fail 17 "git archive HEAD in the clone failed."
  elif [ "$PM" = npm ]; then
    git -C "$SRC_DIR" archive --format=tar "HEAD:$COMPONENT" | tar -xf - -C "$stage" ||
      fail 17 "git archive HEAD:$COMPONENT in the clone failed."
  else
    depth=$(( $(tr -cd / <<<"$COMPONENT" | wc -c) + 1 ))
    git -C "$SRC_DIR" archive --format=tar HEAD -- ":(literal)$COMPONENT" |
      tar -xf - -C "$stage" --strip-components="$depth" ||
      fail 17 "git archive HEAD -- $COMPONENT in the clone failed."
  fi
  while IFS= read -r -d '' path; do
    path="${path%/}"
    mkdir -p "$stage/$(dirname "$path")"
    mv "$path" "$stage/$path"
  done < <(git ls-files -z --others --directory)
  cd "$stage"
}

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
    stage_source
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
