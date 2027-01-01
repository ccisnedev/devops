# macss-devops — Repository Governance & Deploy Automation

PowerShell module for automating repository classification, health diagnostics, deploy workflow generation, and application deployment across the **mi-org** GitHub organization.

## Quick Start

```powershell
Import-Module macss-devops

# 1. Classify a repo
Get-RepoInfo -Name panel_ui

# 2. Diagnose health
Test-RepoHealth -Name panel_ui

# 3. Generate deploy workflow
New-DeployWorkflow -Name panel_ui -OutputPath .github/workflows/deploy.yml

# 4. Deploy (from project root)
Publish-FlutterWeb -Publish       # Flutter web apps
Publish-NodeApi -Publish           # Node.js/TS APIs
Invoke-SqlPackage -Publish         # SQL Server databases
```

---

## Metadata Schema

Repository descriptions use a machine-parseable format: `key:value` pairs delimited by `|`.

```
type:flutter-web|stack:dart|deploy:v1.0.0|model:legacy
```

| Key | Values | Required |
|-----|--------|----------|
| `type` | flutter-web, flutter-apk, node-api, sqlserver-db, macss, tooling, documentation, archived, unknown | Yes |
| `stack` | dart, javascript, typescript, sql, csharp, generic | Yes |
| `deploy` | v[semver], none | Yes |
| `model` | legacy, monorepo | Yes |
| `ci` | github-actions, manual, none | No |
| `criticality` | critical, high, medium, low | No |

Full specification: `.github/docs/governance/METADATA_SCHEMA.md`

---

## Cmdlets

### Get-RepoInfo

Query metadata and deploy status of repositories.

**Parameters:**

| Parameter | Type | Required | Description |
|-----------|------|----------|-------------|
| `-Name` | string | Yes (Single) | Repository name |
| `-List` | switch | Yes (List) | List all org repos |
| `-Filter` | hashtable | No | Filter -List results by Type, HasMetadata, DeployStatus, Stack |
| `-Org` | string | No | GitHub org (default: mi-org) |
| `-Json` | switch | No | Output as JSON |

**Output object properties:**

- `Name`, `URL`, `Description` — identity
- `HasMetadata`, `Type`, `Stack`, `RepoType` — parsed metadata
- `GitHubLanguage`, `GitHubTopics`, `IsArchived`, `LastPush` — GitHub API data
- `AutoDetectedStack`, `SuggestedType`, `SuggestedDescription` — auto-detection for repos without metadata
- `DeployStatus` (auto/partial/none), `DeployYAMLExists`, `WorkflowExists`, `TemplateVersion`, `TemplateIsCurrent` — deploy state

**Examples:**

```powershell
# Single repo info
Get-RepoInfo -Name panel_ui

# List all repos with metadata
Get-RepoInfo -List -Filter @{ HasMetadata = $true }

# Find repos without deploy automation
Get-RepoInfo -List -Filter @{ DeployStatus = 'none' }

# Export full inventory as JSON
Get-RepoInfo -List -Json | Out-File inventory.json

# Find all Flutter repos
Get-RepoInfo -List -Filter @{ Stack = 'dart' }
```

---

### Test-RepoHealth

Run health checks on a repository: metadata validity, deploy.yaml presence, workflow existence, template freshness.

**Parameters:**

| Parameter | Type | Required | Description |
|-----------|------|----------|-------------|
| `-Name` | string | Yes | Repository name |
| `-Org` | string | No | GitHub org (default: mi-org) |
| `-Fix` | switch | No | Auto-remediate (not implemented yet) |

**Output object properties:**

- `Name` — repository name
- `HealthStatus` — healthy, degraded, unhealthy, archived
- `Checks` — array of `{ Check, Status, Suggestion }`
- `Actions` — recommended remediation steps

**Checks performed:**

1. Valid metadata description
2. deploy.yaml exists
3. Workflow file exists
4. Template version is current

**Examples:**

```powershell
# Diagnose a single repo
Test-RepoHealth -Name panel_ui

# Check all repos and find unhealthy ones
Get-RepoInfo -List | ForEach-Object { Test-RepoHealth -Name $_.Name } |
    Where-Object { $_.HealthStatus -ne 'healthy' }

# Show only actions needed
$health = Test-RepoHealth -Name my_api
$health.Actions
```

---

### New-DeployWorkflow

Generate a deploy workflow by copying the canonical template for the repo's type.

**Parameters:**

| Parameter | Type | Required | Description |
|-----------|------|----------|-------------|
| `-Name` | string | Yes | Repository name |
| `-OutputPath` | string | Yes | Full path for the generated workflow file |
| `-TemplatePath` | string | No | Directory with canonical templates (auto-resolved if omitted) |
| `-Push` | switch | No | Placeholder for git push after generation |

**Type → Template mapping:**

| Repo type | Template file |
|-----------|--------------|
| flutter-web | deploy.web.yml |
| flutter-apk | deploy.web.yml |
| node-api | deploy.api.yml |
| sqlserver-db | deploy.db.yml |

**Examples:**

```powershell
# Generate workflow for a Flutter web repo
New-DeployWorkflow -Name panel_ui -OutputPath .github/workflows/deploy.yml

# Generate with explicit template directory
New-DeployWorkflow -Name my_api -OutputPath .github/workflows/deploy.yml `
    -TemplatePath C:\Code\mi-org\.github\templates\workflows
```

**Prerequisites:**
- Repo must have valid metadata description (run `Get-RepoInfo` first)
- Repo must have `deploy.yaml` (run `Publish-*` with `-Init` to generate)

---

### Publish-FlutterWeb

Build and deploy Flutter Web apps to a remote Linux server via SSH.

**Parameters:**

| Parameter | Type | Description |
|-----------|------|-------------|
| `-Init` | switch | Generate deploy.yaml in current directory |
| `-Publish` | switch | Build, package, upload, and deploy |
| `-DeployReport` | switch | Dry-run: show what -Publish would do |

**deploy.yaml for flutter-web:**

```yaml
version: "1.0"
type: flutter-web
server: web-server     # alias from ~/.ssh/config
port: 8080             # nginx port
```

**Examples:**

```powershell
# First time: generate config
cd C:\Code\my_flutter_app
Publish-FlutterWeb -Init

# Preview what will happen
Publish-FlutterWeb -DeployReport

# Deploy
Publish-FlutterWeb -Publish
```

**Requires:** Flutter SDK, SSH config for server, nginx on server, powershell-yaml module.

---

### New-DeployUser

Create a server's deploy account through the administrator's ssh alias (ADR 0024): `deploy` by default, no password, no sudo, not in `sudo`/`wheel`/`admin`/`docker`; a dedicated key `~/.ssh/<vm>-<user>` and the alias `<vm>-<user>`.

**Parameters:** `-Server` (administrator alias), `-User` (default `deploy`), `-Plan`, `-Apply`, `-AutoApprove`, `-SshConfigPath`, `-KeyPath`.

Idempotent; an existing account with admin rights is a blocker (it is never changed). Per-app folders and nginx sites are not created here: the `-Plan` of each `Publish-*` gives the command.

```powershell
New-DeployUser -Server web -Plan
New-DeployUser -Server web -Apply   # then: ssh web-deploy
```

---

### Publish-StaticWeb

Build any static site (Next.js export, Vite, Astro, Flutter Web) with the command declared in `publish.yaml` and publish it to a Linux server with nginx via SSH (ADR 0023).

**Parameters:** `-Init`, `-Plan`, `-Apply`, `-ShowReleases`, `-RollbackTo <previous|release>`, `-PruneReleases [-Keep <n>]`, `-EnvFile` (default `.env`; its `MACSS_DEPLOY_SSH_ALIAS` names the target and its other keys reach the build), `-AutoApprove`, `-Force`, `-AllowDirty`.

**publish.yaml:**

```yaml
name: panel            # optional; defaults to the package name without scope
port: 4100
build:
  command: npm run build
  output: out
routing: files         # spa (default) | files
releases:
  keep: 5              # optional; without it no release is ever deleted
```

Each release is `v{version}+{commit}` under `/var/www/<name>/releases`; `current` moves atomically; the final check reads `macss-release.json` on the port and requires that exact release.

```powershell
Publish-StaticWeb -Init
Publish-StaticWeb -Plan -EnvFile .env.uat
Publish-StaticWeb -Apply -EnvFile .env.production
Publish-StaticWeb -EnvFile .env.production -ShowReleases                 # releases on the server, current and previous
Publish-StaticWeb -EnvFile .env.production -RollbackTo previous         # plan only
Publish-StaticWeb -EnvFile .env.production -RollbackTo previous -Apply  # move current, verify, revert on failure
Publish-StaticWeb -EnvFile .env.production -PruneReleases               # which old releases would be deleted, and the space freed
Publish-StaticWeb -EnvFile .env.production -PruneReleases -Apply        # delete them
```

Every deploy and rollback appends a line to `<app>/.macss/history` (UTC time, action, from, to, user@machine); `previous` is the release left in the last change, so repeating `-RollbackTo previous` undoes a rollback. Deploy and rollback hold `flock` on `<app>/.macss/lock` (ADR 0026).

Release retention (ADR 0033, also in `Publish-NodeApi` and `Publish-DartApi`): with `releases.keep: N` (integer, minimum 2, `current` included), after a deploy whose final check passed, a separate step (its own ssh, same lock) deletes the releases least recently used until N remain. Never deleted: `current`, `previous`, the release just deployed, a release a process uses (its working directory, executable, an open or mapped file, an absolute path in its command line, a pm2 process registered from it even if stopped, or in pm2's resurrect dump, a systemd unit's `WorkingDirectory`/`ExecStart`), a process started through `<app>/current/...` with its working directory elsewhere (mapped to the release `current` was when it started: each switch now records `<boot_id>:<ticks>` as a sixth history field, so this survives clock steps such as a VM resuming from saved state, and a symlink mtime changed by `cp -a` or `touch -h`; switches written by older versions carry no ticks and are not placed by date, so a process started before the first switch made with this version gives "unknown"; if it cannot be told, nothing is deleted), or anything that is not a module release (a name not shaped like `v1.2.3+abc1234`, e.g. a `backup_2024` folder; a symlink). Without a `previous` in the history, the most recent release after `current` is kept as "previous probable". Protected releases count toward N, except non-module entries. If `current` does not point exactly at `releases/<release>` (a chain such as `current -> live -> releases/X`, or a subfolder), nothing is deleted. Order is the last time a release was `current` (deploy, rollback or revert in the history), then the deploy date. If what is in use cannot be determined (e.g. pm2 data but no `node` to read it, or pm2, node or `systemctl show` not answering within 30 s, killed 5 s later if they ignore SIGTERM), nothing is deleted and the lock is released. A failed or skipped retention after a deploy is a warning, never a failed deploy. `-Plan` shows what would be deleted and the space freed; `-ShowReleases` marks it; `-PruneReleases` (plan) / `-PruneReleases -Apply` does the same without deploying (`-Keep <n>` overrides `releases.keep`). Releases are renamed to `releases/.prune-<release>-<pid>` under the lock and deleted after it is released, so a rollback is not blocked while gigabytes are removed; leftovers of an interrupted prune are shown as "a medio borrar" and swept by the next one (only folders recorded in `prune.log` whose deleting process is gone; a hand-made `.prune-*` folder is never touched). Each deletion is recorded in `<app>/.macss/prune.log`; the history (one line per change of `current`) is unchanged, so older module versions keep reading `previous`. Data the app writes inside its release directory is deleted with it: keep it in `shared/`. Only this user's processes are visible to the probe, plus what pm2 and systemd declare; a cron job starting from an old release path is not seen (use `<app>/current/`).

---

### Invoke-FlutterBuild

Build a Flutter app into `release/` (ADR 0018). Run it from the folder with `pubspec.yaml`.

**Parameters:** `-Apk` (default when no platform is given), `-AppBundle`, `-Web`, `-Windows`, `-SplitPerAbi` (APK only), `-AllowDebugSigning` (App Bundle only), `-EnvFile`.

**Env file:** every key except `MACSS_*` becomes a dart-define; `MACSS_FLUTTER_FLAVOR` is the Android flavor. With `.env.example`, missing or empty keys fail before compiling.

```powershell
Invoke-FlutterBuild -Apk -EnvFile .env.uat                          # release/app_<name>_v<version>_uat.apk
$aab = Invoke-FlutterBuild -AppBundle -EnvFile .env.production      # returns the absolute path of the .aab
```

`-AppBundle` reads the signing certificate of the generated file with `keytool` (from `JAVA_HOME` or `PATH`) and fails if it is unsigned or signed with the Android debug certificate (ADR 0032). `-AllowDebugSigning` accepts the debug certificate, for example to check in CI that the project compiles. The upload key is the project's own Gradle setup (`android/key.properties`).

---

### Publish-AppGoogle

Publish an already built and signed Android App Bundle to a Google Play track through the Google Play Developer API (ADR 0028). Run it from the folder with `pubspec.yaml`. It does not build: use `Invoke-FlutterBuild -AppBundle`.

**Parameters:** `-Plan`, `-Apply`, `-Bundle <path.aab>` (required), `-EnvFile` (default `.env`), `-AutoApprove`.

**Env file:** `DEPLOY_SERVICE_ACCOUNT` (impersonated with gcloud), `PLAY_PACKAGE_NAME`, `PLAY_TRACK` (no default), `PLAY_RELEASE_STATUS` (`completed` | `draft`), `PLAY_RELEASE_NOTES_DIR` (one `<bcp47-tag>.txt` per locale, 500 characters max).

```powershell
Publish-AppGoogle -Plan  -EnvFile .env.production -Bundle dist/app-release.aab
Publish-AppGoogle -Apply -EnvFile .env.production -Bundle dist/app-release.aab
```

It stops once Google has the changes. Without managed publishing, Google releases a `completed` release as soon as it is approved. Do not run `-Plan` while another `-Apply` with the same account is in progress: Google allows one open edit per account.

---

### Invoke-DartBuild

Compile a Dart CLI to a single-file native executable with `dart compile exe`, one binary per environment (ADR 0029). Run it from the folder with `pubspec.yaml`. It does not use `dart build cli`, which in Dart 3.11 is in preview and does not accept `-D`.

**Parameters:** `-EnvFile`, `-Name`, `-Target`, `-OutputDir` (default `release`), `-TargetOs`, `-TargetArch`.

**Env file:** every key except `MACSS_*` becomes `-DKEY=value` (`String.fromEnvironment`). The key ending in `BINARY_NAME` (`MA_BINARY_NAME=ma-uat`) names the binary; `.exe` is added only for Windows. Values with commas are rejected. With `.env.example`, missing or empty keys fail before compiling.

```powershell
Invoke-DartBuild -EnvFile .env.uat                    # release/ma-uat.exe
Invoke-DartBuild -EnvFile .env.production -TargetOs linux -TargetArch x64   # release/ma (ELF)
```

---

### Publish-NodeApi

Deploy a Node.js/TypeScript API to a Linux server via SSH, as versioned releases with a `current` symlink, run by pm2 or systemd and checked by a healthcheck on `{api.basePath}/health`.

**Parameters:** `-Init`, `-Plan`, `-Apply`, `-ShowReleases`, `-RollbackTo <previous|release>`, `-PruneReleases [-Keep <n>]`, `-EnvFile` (default `.env`; its `MACSS_DEPLOY_SSH_ALIAS` names the target), `-AutoApprove`, `-AllowDirty`, `-PushShared`.

**publish.yaml:**

```yaml
runtime:
  processManager: pm2       # or systemd
  build: false              # true: npm/pnpm run build (TypeScript); false: ship the source. Both build from git HEAD
  entrypoint: server.js
  useSudo: false
  sharedPaths: []           # e.g. [.env, uploads]: live in <app>/shared and survive releases
api:
  basePath: /api/v1         # or "modularApi": { "basePath": ... } in package.json
health:
  retries: 6
  interval: 3
  releaseField: release     # optional: JSON field of the healthcheck that names the release
```

**Build.** The artifact is built from the commit, never in the project folder (ADR 0031): a shallow git clone of HEAD (only that commit, with its `.git`) is made in a Linux temp dir (`mktemp -d`; on Windows inside WSL, on its own filesystem, not `/mnt/c`), and there, in the component's folder of the clone, `build: true` runs `npm ci` (with devDependencies), `npm run build` and `npm ci --omit=dev`; `build: false` runs `npm ci --omit=dev`. Native modules (`*.node`) are therefore compiled for Linux, and the local `node_modules`, `dist` and generated files stay untouched, even while `npm run dev` holds them open. `build: true` ships the entrypoint's top folder (`dist/`), production `node_modules`, `package.json` and a versioned pm2 ecosystem (`ecosystem.config.json`, `.cjs` or `.js`). The checkout has no line-ending conversion (`core.autocrlf=false`; `.gitattributes` still applies: `eol=crlf` gives CRLF), so shell scripts run by the build keep LF even with `core.autocrlf=true`; `build: false` packages the source as `git archive` gives it, as before the clone (`export-ignore` leaves files out; with npm it is the component's tree, so only the component's `.gitattributes` apply; with pnpm the whole repo's); a tracked file that an install script changes ships as committed. Builds that call git work as in the project folder (issue #221): `git status --porcelain` is empty, `git archive HEAD -- .` from the component folder works, and `git rev-parse HEAD` is the real commit, with the same short sha as the release. The clone has no history (`git describe` only sees tags on HEAD, `git rev-list --count HEAD` is 1) and no remote; it holds the whole repo, so with npm configs found by walking up from the component (a root `.npmrc`, `tsconfig`, or `package.json` with `workspaces`) now apply; inherited `GIT_DIR`/`GIT_WORK_TREE`/`GIT_INDEX_FILE` are dropped, so a build started from a git hook uses the clone; Git LFS files stay as pointers and submodules are empty folders. The project repo is only read (objects and refs): nothing is written to it. git is required in the build environment (inside WSL on Windows). Before writing the tarball it only checks that the entrypoint exists; native modules are not inspected: if the app loads a wrong binary, its `/health` must fail. Only committed files reach the build: commit the lockfile, and note that a gitignored `.npmrc` is not used (the plan warns; the WSL `~/.npmrc` is used, not the Windows one). macOS cannot build (native modules would come out for macOS): the plan shows a blocker. Uncommitted changes in the component make `-Apply` refuse; `-AllowDirty` deploys HEAD without them and tags the release `-dirty`. A git repository is required in both modes. The plan's `Origen` row says which commit and where. The `Node` row shows `node -v` of the build environment (the PATH node, as the build uses it) and of the server (for the deploy user, found like the app's start: nvm if present, then PATH): if the majors differ, or either version cannot be read, `-Plan` shows a blocker naming which Node major to install where, and `-Apply` re-reads both and refuses before building or uploading. There is no opt-out. Only that node is compared: if pm2 runs the app with another one (`interpreter`, or the daemon's node in cluster mode), the app's `/health` must catch it.

**Package manager (ADR 0034).** No `publish.yaml` key: the `packageManager` field of the nearest `package.json` that has one, from the component folder up to the repository root, decides. Absent or `npm@…`: npm, as above (the build environment's npm). `pnpm@X.Y.Z` with X ≥ 10: the whole repository at HEAD (the clone always holds it; the workspace root, lockfile, `pnpm-workspace.yaml`, patches and sibling packages can be above the component), that exact pnpm installed with `npm install --prefix <tmp>/pm pnpm@X.Y.Z` (no Corepack, nothing global), and in the component folder `pnpm install --frozen-lockfile` (both modes), `pnpm run build` (`build: true`) and `pnpm --filter . deploy --prod --config.force-legacy-deploy=false <tmp>/prod`. The package is the build output, `package.json` and the pm2 ecosystem from the component folder, plus `node_modules` from the deploy folder (so a package `.gitignore` listing `dist` does not drop it). The frozen install runs in both modes because `pnpm deploy` alone ships a patch missing from the lockfile unpatched, with exit 0; it fails on an outdated lockfile, a patch missing from the lockfile, a patch edited after it, a patch that no longer applies or one that matches no package, and its `ERR_PNPM_*` message is shown as is. Anything else (`yarn@…`, `bun@…`, `pnpm@9…`, a range, a tag, a `+sha…` suffix) is a `-Plan` blocker naming the file and the field, and `-Apply` refuses before building, connecting or uploading. With pnpm the clean-tree guard covers the whole repository. The `Origen` row names the commit, the tree (whole repository and component path), pnpm's version and the file that declares it; the build log shows `pnpm -v`. Requires pnpm 10 or later (pnpm 9's deploy re-resolves dependencies instead of using the lockfile). Limits: the release's `node_modules` is a fresh production install, so anything a build writes into `node_modules` (e.g. a generated database client in its default location) is not shipped: generate it into the build output; `pnpm deploy` needs a workspace (a single-package project adds a settings-only `pnpm-workspace.yaml`), and pnpm 10.0 to 12.1 needs `injectWorkspacePackages: true` (pnpm's own errors say so); internal packages ship as `pnpm pack` would publish them; `pnpm deploy` does not run install scripts of workspace packages or `file:` tarballs, so a native addon must come from a registry (with `onlyBuiltDependencies`); the pnpm store lives in the build environment's home; dependencies whose install script downloads a binary need that host from the build environment.

Each release is `v{version}+{commit}` under `/opt/app/<name>/releases`, with its `RELEASE` file and its own `.env` copy (unless `.env` is a shared path). `PORT` must be declared in the env file.

**Env file and bash.** With pm2 and no ecosystem (no `runtime.env` / `runtime.processes`, and no `ecosystem.config.*` committed in the project: the package is built from `HEAD`, so an uncommitted one does not travel), the server loads the release `.env` with bash (`set -a; . .env`) to start the app; `Publish-DartApi` does the same. dotenv accepts `DRIVER=ODBC Driver 17`, bash does not: it runs `Driver` as a command. Quote such values with single quotes (`DRIVER='ODBC Driver 17'`); the app gets the value without the quotes. Before uploading anything, the local env file (`MACSS_DEPLOY_*` keys excluded) is read the way bash would read it, without running it. Errors are a blocker in `-Plan` (`Env file` row) and `-Apply` and `-PushShared` refuse: unquoted whitespace, spaces around `=`, a key that is not an ASCII bash name (`MY-KEY`, `EXPORT KEY=v`), a line that is not an assignment, an unclosed quote, a bash read-only variable (`UID`, `EUID`, `PPID`, `SHELLOPTS`, `BASHOPTS`, `BASH_VERSINFO`), a `${...}` bash cannot evaluate (empty, unclosed, invalid name, indirect `${!var}`) or that aborts when unset (`${VAR?}`, `${VAR:?msg}`), `$(...)` or backticks outside single quotes, an unquoted `;` `&` `|` `<` `>` `(` `)`, or a trailing `\`. These are warnings, because bash loads them with another value: `$` outside single quotes (including `${VAR:-default}`, `$[...]` and `$'...'`), an unquoted `~` at the start or after `:`, `KEY+=value`, quotes inside an unquoted value (`{"a":1}`), and an unquoted backslash. Quoted values may span lines (PEM keys). Messages give the line and the key, never the value. On the server the release `.env` is test-loaded in a subshell twice. `Install-NodeApi.sh` does it before moving `current` (exit 9): that covers a `shared/.env`, which the local check does not see, and the app stays on the running release. `Manage-NodeProcess.sh` does it again before `pm2 delete`, for files edited on the server between the two steps and for `-RollbackTo`: the running process is left as it was (`current` already points to the new release: fix the file and deploy again, or, with `Publish-NodeApi`, run `-RollbackTo previous`). Both print the line and key, never bash's message (it can quote part of a value). systemd reads the file with `EnvironmentFile=` and is not checked.

**pm2 ecosystem.** With `runtime.env` or `runtime.processes` in `publish.yaml`, the module generates the release's `ecosystem.config.json` (it wins over a versioned one) with every app's `cwd` set to `/opt/app/<name>/current` (a relative `cwd` goes under `current`; an absolute one outside `current` is an error). A hand-written `ecosystem.config.json`, `.cjs` or `.js` must give every app an absolute `cwd` equal to `current` or inside it (`cwd: '/opt/app/<name>/current'`; `__dirname`, a relative or a missing `cwd` resolve to the physical release, so pm2 pins the app there and later restarts and rollbacks keep running old code), and its `script` must not resolve inside `releases/` (no `path.join(__dirname, ...)`: keep it relative). Otherwise nothing is deployed (ADR 0005 §4): a generated or hand-written `.json` is checked in `-Plan` (a blocker naming the apps) and by `-Apply` before confirming, so nothing is uploaded; a `.js`/`.cjs` is code and is not run on the operator machine: the plan says the server checks it, and the server evaluates it like pm2 (`.json` as a JavaScript expression via `vm`, BOM and comments accepted, no `require`, a trailing `//` comment needs a final newline; `.cjs`/`.js` with `require` from the release folder) before moving `current`, failing with exit 7 (an app does not comply) or 8 (could not be evaluated: throws, hangs, ESM `export default`, an app without `script`), leaving `current`, the history and the running process untouched (the uploaded release stays unactivated in `releases/`). The same check runs before `pm2 delete` on every ecosystem start. `-RollbackTo -Plan` (pm2 only) evaluates the target's ecosystem, and only the target's (`-ShowReleases` evaluates none), blocks it if it fails the check, and the switch re-checks it before moving `current`; the automatic revert of a failed rollback never refuses (it only warns: the origin was already running that way). There is no opt-out: add the `cwd`, or declare `runtime.processes` and drop the hand-written file.

**Healthcheck.** `GET http://127.0.0.1:<PORT><basePath>/health` on the server, up to `health.retries` attempts `health.interval` seconds apart. Each attempt goes direct (never through a proxy, even if the deploy user has `http_proxy` or `ALL_PROXY` set), is capped at 10 s (5 s to connect) and passes only with a complete 2xx response; redirects are not followed, so a 3xx fails. A timed-out, refused or non-2xx attempt is retried, and the output says why (the HTTP code received, or no answer within 10 s).

**Release identity (`health.releaseField`).** With it, the deploy requires the healthcheck to answer the new release, a rollback the target, and the automatic revert the origin: that proves the healthcheck response was produced by the expected release's code (ADR 0027 §6 lists what it does not see). A different value, a missing field or a body that is not a JSON object fails, and the error shows the expected and the received id. Without it, everything still works, but the plans and the deploy summary warn that the verification only detects common operational failures and does not prove which code answers. The app reads the id from the `RELEASE` file of its own code (the line `release=<id>`), relative to the source file that reads it, never from the working directory or an environment variable: if other code runs, it answers another id. With the key, a release deployed before its app exposed the field cannot be a rollback target: it answers without the field, so the rollback fails on identity and reverts. To go back to one of those, remove `health.releaseField` from `publish.yaml` for that rollback and accept the plan's `Identidad` warning.

The fragments assume an Express `app`; with another framework, answer the same JSON. `RELEASE` exists only in a deployed release, so the read is wrapped: without it (local development, tests) the app still starts and `/health` answers without the field.

```js
// health.js (CommonJS), at the release root next to package.json and RELEASE.
// From dist/health.js the file is path.join(__dirname, '..', 'RELEASE').
const fs = require('fs');
const path = require('path');

let release;
try {
  release = (fs.readFileSync(path.join(__dirname, 'RELEASE'), 'utf8').match(/^release=(.*)$/m) || [])[1];
} catch { /* no RELEASE: not a deployed release */ }

module.exports = (app) => app.get('/health', (req, res) => res.json({ status: 'ok', release }));
```

```js
// dist/health.js (ESM, compiled to dist/): RELEASE is one level up.
// At the release root it is new URL('./RELEASE', import.meta.url).
import { readFileSync } from 'node:fs';

let release;
try {
  release = (readFileSync(new URL('../RELEASE', import.meta.url), 'utf8').match(/^release=(.*)$/m) || [])[1];
} catch { /* no RELEASE: not a deployed release */ }

export const health = (app) => app.get('/health', (req, res) => res.json({ status: 'ok', release }));
```

```powershell
Publish-NodeApi -Init
Publish-NodeApi -Plan -EnvFile .env.uat
Publish-NodeApi -Apply -EnvFile .env.production
Publish-NodeApi -EnvFile .env.production -ShowReleases                 # releases on the server, current and previous
Publish-NodeApi -EnvFile .env.production -RollbackTo previous         # plan only
Publish-NodeApi -EnvFile .env.production -RollbackTo previous -Apply  # move current, restart, verify, revert on failure
Publish-NodeApi -EnvFile .env.production -PruneReleases               # old releases that releases.keep would delete (plan only)
```

With `releases.keep: N` in publish.yaml, the releases beyond N are deleted after a deploy whose healthcheck passed (same rules as `Publish-StaticWeb`, ADR 0033); a failed healthcheck deletes nothing. `Publish-DartApi` does the same and also has `-PruneReleases`.

A rollback brings back the release code, its `.env` and its `ecosystem.config.json`; it does not bring back the database, `shared/` or the server's Node version, and the plan says so. The plan says where each release's `.env` comes from (a file or a link inside the release, `shared/.env`, or a link elsewhere, shown with its path as a warning even when both releases link to the same file), lists `.env` keys present in only one of the two releases (names only, never values) and the `PORT` of each (a change is a warning: nginx still points at the current port). A target without `PORT` is a blocker, and the server checks again, under the lock, that the target still declares the `PORT` the plan saw before moving `current`. `-Apply` restarts the process the same way a deploy does, then runs the deploy's healthcheck on the target's port (with `health.releaseField`, it must answer the target release; a healthcheck that never answers is cut at 10 s per attempt, fails and reverts). In both cases a process probe catches common operational failures: a process that was not restarted or runs from another release (its working directory or its script), a start with inline code (`--eval`, `-e`, `--print`, `-p`, `-pe`, `--run`, `-i`, a `-` script, also spelled with `_`), and a port served by another process (systemd: the MainPID or a descendant; pm2 fork: an app process; pm2 cluster: the pm2 daemon, only when the app runs in cluster mode). pm2 processes are selected by their resolved paths and by the names the ecosystem declares, so an alias outside the app folder does not hide one. The probe does not parse `-r`/`--import`/`--loader`/`--env-file` values or `NODE_OPTIONS`: without `health.releaseField` the start configuration is trusted; ADR 0027 §6 lists the limits. A process probe that does not finish (ssh fails, a non-zero exit, or output without its end marker) is a failure too; on any failure it moves `current` back, restarts and checks again. If the revert cannot move `current` either, the error says where `current` was left, as the server reports it. The printed manual commands (symlink and restart) can be pasted as-is in pwsh 7 and in Windows PowerShell 5.1, even when a release name or the ecosystem path has a space, a quote (single or double), `$`, a backtick or `;`; the deploy user's shell on the server must be bash. Deploys and rollbacks append to `<app>/.macss/history` and hold `flock` on `<app>/.macss/lock` (ADR 0026, ADR 0027).

**Requires:** git, Node.js/npm on Linux for the build (inside WSL on Windows, plus `python3`, `make` and a C compiler for native modules), Node.js (same major as the build), pm2 or systemd and `flock` on the server, SSH config, powershell-yaml module.

---

### Invoke-SqlPackage

Declarative SQL Server database deployment via sqlpackage.exe.

**Parameters:**

| Parameter | Type | Description |
|-----------|------|-------------|
| `-Init` | switch | Generate sqlpackage.yaml and .env |
| `-Publish` | switch | Build dacpac and deploy to server |
| `-DeployReport` | switch | Show diff without modifying database |
| `-Script` | switch | Generate .sql script of changes |
| `-Extract` | switch | Capture current server schema as dacpac |
| `-Export` | switch | Export schema + data as bacpac |
| `-Import` | switch | Import bacpac to server |

**Examples:**

```powershell
cd C:\Code\my_sql_project
Invoke-SqlPackage -Init
Invoke-SqlPackage -DeployReport
Invoke-SqlPackage -Publish
Invoke-SqlPackage -Script
Invoke-SqlPackage -Extract
```

**Requires:** sqlpackage.exe in PATH, dotnet SDK, .sqlproj file, sqlpackage.yaml + .env configured.

---

## Common Workflows

### Classify a new repo

```powershell
# 1. Check current state
$info = Get-RepoInfo -Name my_new_repo
$info.SuggestedDescription   # auto-detected suggestion

# 2. Apply metadata (if suggestion is correct)
gh api -X PATCH repos/mi-org/my_new_repo `
    -f description="$($info.SuggestedDescription)"

# 3. Verify
Get-RepoInfo -Name my_new_repo | Select-Object Name, HasMetadata, Type, Stack
```

### Automate deploy for a classified repo

```powershell
# 1. Diagnose
Test-RepoHealth -Name my_repo

# 2. Generate deploy config (from project root)
Publish-FlutterWeb -Init    # or Publish-NodeApi -Init, or Invoke-SqlPackage -Init

# 3. Generate workflow
New-DeployWorkflow -Name my_repo -OutputPath .github/workflows/deploy.yml

# 4. Verify health
Test-RepoHealth -Name my_repo
```

### Org-wide audit

```powershell
# Full inventory
$repos = Get-RepoInfo -List

# Summary
$repos | Group-Object Type | Sort-Object Count -Descending |
    Format-Table Name, Count

# Repos needing attention
$repos | Where-Object { -not $_.HasMetadata } |
    Select-Object Name, SuggestedDescription |
    Format-Table -AutoSize
```

---

## Deploy YAML Schema Reference

| Field | Type | flutter-web | node-api | sqlserver-db |
|-------|------|-------------|----------|--------------|
| `version` | string | "1.0" | "1.0" | "1.0" |
| `type` | string | flutter-web | node-api | sqlserver-db |
| `server` | string | alias | alias | — |
| `port` | int | nginx port | — | — |
| `runtime.processManager` | string | — | systemd/pm2 | — |
| `runtime.nodeVersion` | string | — | ">=18" | — |
| `health.retries` | int | — | 3 | — |
| `health.interval` | int | — | 5 (seconds) | — |

Full specification: `.github/docs/governance/DEPLOY_YAML_SCHEMA.md`

---

## Installation

```powershell
# Install SKILL.md as VS Code prompt file
Install-PSDevOpsSkill
```
