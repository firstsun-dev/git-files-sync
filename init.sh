#!/usr/bin/env bash
# Prepares and verifies this repository; see ./init.sh --help.
# shellcheck disable=SC2329 # the managed core calls the hooks

HARNESS_REQUIRED=(AGENTS.md package.json pnpm-lock.yaml pnpm-workspace.yaml manifest.json versions.json styles.css)
HARNESS_SCOPES="manifest lint typecheck test"
HARNESS_DEFAULT_SCOPES="manifest lint typecheck"

# manifest.json, package.json and versions.json must describe the same release.
check_manifest() {
  node -e '
    const read = (f) => JSON.parse(require("fs").readFileSync(f, "utf8"));
    const m = read("manifest.json"), p = read("package.json"), v = read("versions.json"), errors = [];
    for (const k of ["id", "name", "version", "minAppVersion"]) if (!m[k]) errors.push("manifest.json has no " + k);
    if (m.version !== p.version) errors.push("versions differ: manifest.json " + m.version + ", package.json " + p.version);
    if (v[m.version] ? v[m.version] !== m.minAppVersion : !Object.values(v).includes(m.minAppVersion))
      errors.push("versions.json does not map " + m.version + " to minAppVersion " + m.minAppVersion);
    if (errors.length) { console.error(errors.join("\n")); process.exit(1); }'
}

# scripts/typecheck-compat.mjs, part of the build, downloads the typings of the oldest supported Obsidian once.
compat_typings_cached() {
  node -e '
    const fs = require("fs"), read = (f) => JSON.parse(fs.readFileSync(f, "utf8"));
    const m = read("manifest.json"), target = read("versions.json")[m.version] ?? m.minAppVersion;
    process.exit(fs.existsSync("node_modules/.cache/obsidian-compat/" + target + "/node_modules/obsidian/obsidian.d.ts") ? 0 : 1);' 2>/dev/null
}

repo_verify() {
  case "$1" in
    manifest) if command -v node >/dev/null; then run_shown manifest check_manifest; else result "NOT RUN" manifest "node not found"; fi ;;
    lint) run_script lint ;;
    typecheck) run_shown typecheck node_modules/.bin/tsc -noEmit -skipLibCheck ;; # as in the build script
    test) run_shown test pnpm run test --coverage ;; # as in CI: enforces the thresholds in vitest.config.ts
  esac
}

repo_full() {
  if compat_typings_cached || need_network build; then run_script build; fi
  result SKIP e2e "writes to real GitHub, GitLab or Gitea repositories; run it separately, see docs/testing/real-provider-e2e.md"
}

# >>> firstsun-harness core obsidian@1.3.0 sha256:2a13565bd3657302cbc0fab659c623c05f9443b5da7b1e322131a6ea12ada428 >>>
# Implements Firstsun Harness Standard 1.0. Do not edit: put repository-specific code above this block.
# Everything prefixed _h_/_H_ is private. For hooks: run, run_in, run_shown, run_shown_in, run_script, run_script_private,
# run_script_optional, result, require_path, require_env, need_history, need_network.
set +e -u -o pipefail
unset IFS
_H_SPEC=1.0 _H_TAB=$'\t' _H_NL=$'\n' _H_CR=$'\r'
_H_MODE="" _H_FAILS=0 _H_BLOCKED=0 _H_RESULTS=0 _H_DONE=0 _H_INSTALLING=0 _H_KINDS="" _H_KIND_ERROR=""
_H_LOG="" _H_HINT="" _H_LOG_SHOWN=0 _H_LABEL="" _H_AGAIN=./init.sh

# --- results ----------------------------------------------------------------------------------------------------------------

# result <PASS|WARN|FAIL|SKIP|"NOT RUN"> <subject> <action>
result() {
  if [ "$BASH_SUBSHELL" -gt 0 ]; then # the counters below would be lost, so stop instead of hiding a failure
    printf 'FAIL init.sh: "%s" was reported from a subshell or pipe; call run/result directly, or use run_in\n' "$2" >&3
    kill -TERM $$; exit 1
  fi
  _H_RESULTS=$((_H_RESULTS + 1))
  case "$1" in
    PASS | WARN | SKIP) ;;
    "NOT RUN") [ "$_H_MODE" = check ] || _H_BLOCKED=$((_H_BLOCKED + 1)) ;;
    *) _H_FAILS=$((_H_FAILS + 1)) ;;
  esac
  printf '%s %s: %s\n' "$1" "$2" "$3" >&3
}

# run <label> <command> [arg...]: run one check and record its result. Returns 0 (PASS), 3 (NOT RUN) or 1 (FAIL).
# Its output is treated as sensitive and never printed. run_shown is for tools whose output, and command line, are known to hold no
# credentials, machine-local configuration or remote data. run_in and run_shown_in take a directory below the root first.
run() { _h_exec 0 . "$@"; }
run_in() { _h_exec 0 "$@"; }
run_shown() { _h_exec 1 . "$@"; }
run_shown_in() { _h_exec 1 "$@"; }

_h_ci() { [ -n "${CI:-}${GITHUB_ACTIONS:-}${TF_BUILD:-}${JENKINS_URL:-}" ]; }

# _h_log: set _H_LOG to a new file that only the user can read, outside the worktree.
_h_log() {
  local dir
  dir="$(CDPATH='' cd -P "${TMPDIR:-/tmp}" 2>/dev/null && pwd -P)" || dir=/tmp
  case "$dir/" in "$_H_ROOT"/*) dir=/tmp ;; esac
  _H_LOG="$(mktemp "$dir/harness.XXXXXX" 2>/dev/null)"
}
_h_show_log() { cat "$_H_LOG"; [ -z "$(tail -c 1 "$_H_LOG")" ] || echo; } >&3

# _h_hint <log>: set _H_HINT to a likely cause of a withheld failure. The output is sensitive, so nothing of it is quoted: the text is
# one of the constants below, or the names of files that git tracks and the last lines mention.
_h_hint() {
  local pattern text files
  _H_HINT=""
  while IFS='|' read -r text pattern; do
    if LC_ALL=C grep -Eq -e "$pattern" "$1"; then _H_HINT="; likely cause: $text"; return; fi
  done <<'HINTS'
the lockfile does not match the manifest; update it with the package manager and commit it|ERR_PNPM_OUTDATED_LOCKFILE|npm ci. can only install|lockfile .*needs to be updated
a package is not in the local cache and the run is offline|ERR_PNPM_NO_OFFLINE|ENOTCACHED|network was disabled
the registry refused the credentials or access (401 or 403)|ERR_PNPM_FETCH_40[13]|code E40[13]|40[13] (Unauthorized|Forbidden)
a host could not be reached; check the network, proxy or allowed hosts|ENOTFOUND|EAI_AGAIN|ECONNREFUSED|ECONNRESET|ETIMEDOUT|ERR_PNPM_META_FETCH_FAIL|[Cc]ould not resolve host|dns error|tunneling socket
the disk is full|ENOSPC|[Nn]o space left on device
the process ran out of memory|heap out of memory|Cannot allocate memory
HINTS
  files="$(tail -n 40 "$1" | LC_ALL=C grep -oF -f <(git ls-files 2>/dev/null | grep '/.*[.]') 2>/dev/null | awk '!seen[$0]++ && n++ < 3 { printf "%s%s", (n > 1 ? ", " : ""), $0 }')"
  [ -z "$files" ] || _H_HINT="; its last lines mention $files"
}

# _h_exec <shown: 0|1> <directory> <label> <command> [arg...]
_h_exec() {
  local shown="$1" dir="$2" label="$3" rc start="$SECONDS" note again="$_H_AGAIN"
  shift 3
  if [ ! -d "$dir" ]; then result FAIL "$label" "directory $dir does not exist"; return 1; fi
  if ! (CDPATH='' cd "$dir" && command -v "$1") >/dev/null 2>&1; then
    result "NOT RUN" "$label" "$1 not found"; return 3
  fi
  _H_LABEL="$label" _H_LOG_SHOWN="$shown"
  if [ "$shown" = 1 ] && { [ "${HARNESS_VERBOSE:-}" = 1 ] || _h_ci || ! _h_log; }; then
    (CDPATH='' cd "$dir" && "$@") >&3 2>&1 3>&-
    rc=$?
  else
    [ -n "$_H_LOG" ] || _h_ci || _h_log
    (CDPATH='' cd "$dir" && "$@") >"${_H_LOG:-/dev/null}" 2>&1 3>&-
    rc=$?
    if [ "$shown" = 1 ] && [ "$rc" -ne 0 ]; then _h_show_log; fi
  fi
  if [ "$shown" = 1 ]; then
    note="output above"
    if ! declare -F "$1" >/dev/null; then
      again="$(printf '%q ' "$@")" again="${again% }"
      [ "$dir" = . ] || again="cd $(printf '%q' "$dir") && $again"
    fi
  else note="output withheld, it may hold secrets; ${_H_LOG:+see $_H_LOG}"; [ -n "$_H_LOG" ] || note="${note}no log is kept"; fi
  _H_HINT=""
  if [ "$shown" = 0 ] && [ "$rc" -ne 0 ] && [ -n "$_H_LOG" ]; then _h_hint "$_H_LOG"; fi
  if [ -n "$_H_LOG" ] && { [ "$shown" = 1 ] || [ "$rc" -eq 0 ]; }; then rm -f "$_H_LOG"; fi
  _H_LOG="" _H_LABEL=""
  case "$rc" in
    0) result PASS "$label" "succeeded ($((SECONDS - start))s)" ;;
    127) result "NOT RUN" "$label" "a command it needs was not found (status 127; $note); reproduce: $again"; return 3 ;;
    *) result FAIL "$label" "status $rc ($note)$_H_HINT; reproduce: $again"; return 1 ;;
  esac
}

# run_script <name> [alias...]: run_shown the first of these scripts that package.json defines; FAIL when it defines none, so that a
# renamed or removed gate cannot disappear. run_script_optional: SKIP instead, for a script that is not a gate of this repository.
# run_script_private: run_script with run, for a script that can print sensitive data.
run_script() { _h_script FAIL run_shown "$@"; }
run_script_optional() { _h_script SKIP run_shown "$@"; }
run_script_private() { _h_script FAIL run "$@"; }
_h_script() {
  local name missing="$1" runner="$2" first="$3" pm=npm
  shift 2
  case " $_H_KINDS " in *" pnpm "*) pm=pnpm ;; esac
  if ! command -v node >/dev/null 2>&1; then result "NOT RUN" "$first" "node not found"; return 3; fi
  for name in "$@"; do
    node -e 'const s = require(process.argv[1]).scripts || {}; process.exit(Object.keys(s).includes(process.argv[2]) ? 0 : 9)' \
      "$_H_ROOT/package.json" "$name" >/dev/null 2>&1
    case $? in
      0) "$runner" "$name" "$pm" run "$name"; return ;;
      9) ;;
      *) result FAIL "$first" "cannot read package.json"; return 1 ;;
    esac
  done
  if [ "$missing" = SKIP ]; then result SKIP "$first" "package.json defines no such script"; return; fi
  result FAIL "$first" "package.json defines no such script; define it, or remove this check from init.sh if it is not a gate here"; return 1
}

# require_path <path>: structural requirement, for repo_check.
require_path() { [ -e "$1" ] || { result FAIL "$1" "required path is missing"; return 1; }; }

# need_history <label> / need_network <label>: use as "if need_history scan; then run scan ...; fi".
need_history() {
  [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = false ] && return 0
  result "NOT RUN" "$1" "needs full git history; run git fetch --unshallow, or fetch-depth: 0 in CI"; return 3
}
need_network() {
  [ "${HARNESS_OFFLINE:-}" = 1 ] || return 0
  result "NOT RUN" "$1" "needs the network and HARNESS_OFFLINE=1 is set"; return 3
}

# _h_hook <function> [arg...]: call a repository hook. A non-zero return that no result explains is a failure. Whatever the hook
# prints outside run and result is unclassified, so it is discarded.
_h_hook() {
  local name="$1" rc fails="$_H_FAILS" blocked="$_H_BLOCKED"
  declare -F "$name" >/dev/null || return 0
  shift
  "$name" "$@" >/dev/null 2>&1
  rc=$?
  CDPATH='' cd "$_H_ROOT" || exit 1
  if [ "$rc" -ne 0 ] && [ "$_H_FAILS" -eq "$fails" ] && { [ "$rc" -ne 3 ] || [ "$_H_BLOCKED" -eq "$blocked" ]; }; then
    result FAIL "$name" "returned $rc without reporting why; write each check as: run <label> <command>"
  fi
}

# _h_gate <function> [arg...]: a hook that must report at least one result.
_h_gate() {
  local before="$_H_RESULTS"
  _h_hook "$@"
  [ "$_H_RESULTS" -gt "$before" ] || result "NOT RUN" "$*" "no check is defined for it in init.sh"
}

# --- dependency kinds: dep_<kind>_dir, _inputs, _tool, _install; optional _runtime, _env, _version, _pinned, _prereq ------------------------------

_h_tracked() { git ls-files --error-unmatch -- "$1" >/dev/null 2>&1; }
_h_offline() { if [ "${HARNESS_OFFLINE:-}" = 1 ]; then echo --offline; else echo --prefer-offline; fi; }

# _h_manifests <name>: every manifest with this name, workspace members included.
_h_manifests() {
  git -c core.quotePath=false ls-files -co --exclude-standard -- "$1" "*/$1" ':(exclude,glob)**/node_modules/**' 2>/dev/null ||
    find . \( -name node_modules -o -name .venv \) -prune -o -name "$1" -print
}
# --check must not trigger a version manager that installs on demand (HS-CHECK-3).
_h_node_version() {
  if [ "$_H_MODE" = check ]; then
    case "$(command -v node)" in */.volta/* | */volta/* | */mise/shims/* | */.proto/*) return 1 ;; esac
  fi
  node -v
}
_h_node_pinned() { grep -Eq "\"packageManager\"[[:space:]]*:[[:space:]]*\"$1@[0-9]+\.[0-9]+\.[0-9]+" package.json; }
_h_node_inputs() {
  _h_manifests package.json
  printf '%s\n' .nvmrc .node-version
  if _h_tracked .npmrc; then echo .npmrc; fi # an untracked .npmrc is machine-local and may hold a token
}

dep_pnpm_dir() { echo node_modules; }
dep_pnpm_tool() { echo node pnpm; }
dep_pnpm_runtime() { _h_node_version; }
dep_pnpm_version() { COREPACK_ENABLE_NETWORK=0 pnpm --version; }
dep_pnpm_pinned() { _h_node_pinned pnpm; }
dep_pnpm_inputs() { _h_node_inputs; printf '%s\n' pnpm-lock.yaml pnpm-workspace.yaml .pnpmfile.cjs; }
dep_pnpm_install() { pnpm install --frozen-lockfile "$(_h_offline)" --config.confirmModulesPurge=false; }

dep_npm_dir() { echo node_modules; }
dep_npm_tool() { echo node npm; }
dep_npm_runtime() { _h_node_version; }
dep_npm_version() { COREPACK_ENABLE_NETWORK=0 npm --version; }
dep_npm_pinned() { _h_node_pinned npm; }
dep_npm_inputs() { _h_node_inputs; printf '%s\n' package-lock.json npm-shrinkwrap.json; }
dep_npm_install() { npm ci "$(_h_offline)" --no-audit --no-fund; }

dep_uv_dir() { echo .venv; }
dep_uv_tool() { echo uv; }
dep_uv_inputs() { _h_manifests pyproject.toml; printf '%s\n' uv.lock uv.toml .python-version; }
dep_uv_env() { [ -x .venv/bin/python ] && sed -n 's/^version\(_info\)\{0,1\} *= *//p' .venv/pyvenv.cfg; }
dep_uv_version() { uv --version; }
dep_uv_pinned() { grep -hEq '^required-version[[:space:]]*=[[:space:]]*"==[0-9]+\.[0-9]+\.[0-9]+"' pyproject.toml uv.toml 2>/dev/null; }
dep_uv_prereq() {
  # uv would install into, or delete and recreate, an environment that something else created.
  if [ -d .venv ] && [ -n "$(ls -A .venv)" ] && ! grep -q '^uv *=' .venv/pyvenv.cfg 2>/dev/null; then
    echo ".venv was not created by uv and is left untouched; to replace it: mv .venv .venv.old && ./init.sh"; return 1
  fi
  uv python find >/dev/null 2>&1 || { echo "no Python satisfies the project; install one, for example with: uv python install"; return 3; }
}
dep_uv_install() {
  set -- --locked
  if [ "${HARNESS_OFFLINE:-}" = 1 ]; then set -- "$@" --offline; fi
  # Scripts in a moved or copied .venv still point at the old tree, which uv sync alone does not notice.
  if [ -x .venv/bin/python ] && [ -f .venv/bin/activate ] && ! grep -qF "$_H_ROOT/.venv" .venv/bin/activate; then
    uv venv --allow-existing .venv || return
    set -- "$@" --reinstall
  fi
  uv sync "$@"
}

# _h_detect: print the kinds the lockfiles imply, or fail with the reason.
_h_detect() {
  local pnpm=0 npm=0 pinned=""
  if [ -f package.json ]; then
    [ ! -f pnpm-lock.yaml ] || pnpm=1
    if [ -f package-lock.json ] || [ -f npm-shrinkwrap.json ]; then npm=1; fi
    if grep -Eq '"packageManager"[[:space:]]*:[[:space:]]*"pnpm@' package.json; then pinned=pnpm
    elif grep -Eq '"packageManager"[[:space:]]*:[[:space:]]*"npm@' package.json; then pinned=npm; fi
    if [ "$pnpm$npm" = 11 ] && [ -z "$pinned" ]; then
      echo "both pnpm and npm lockfiles exist; remove one, or set HARNESS_DEPS in init.sh"; return 1
    elif [ "$pnpm$npm" = 11 ]; then echo "$pinned"
    elif [ "$pnpm" = 1 ]; then echo pnpm
    elif [ "$npm" = 1 ]; then echo npm
    elif [ -f yarn.lock ] || [ -f bun.lock ] || [ -f bun.lockb ]; then
      echo "this lockfile is not built in; define a dependency kind and set HARNESS_DEPS in init.sh"; return 1
    elif grep -Eq '"(dependencies|devDependencies|optionalDependencies)"' package.json; then
      echo "${pinned:-npm}" # no lockfile: the frozen install fails and says so
    fi
  fi
  if [ -f uv.lock ] || { [ -f pyproject.toml ] && grep -q '^\[tool\.uv' pyproject.toml; }; then echo uv; fi
}

# _h_kinds: set _H_KINDS from HARNESS_DEPS, or _H_KIND_ERROR.
_h_kinds() {
  local entry kind part detected
  for entry in ${HARNESS_DEPS-auto}; do
    if [ "$entry" = auto ]; then
      detected="$(_h_detect)" || { _H_KIND_ERROR="${detected##*"$_H_NL"}"; return; }
    else detected="$entry"; fi
    for kind in $detected; do
      case "$("dep_${kind}_dir" 2>/dev/null)" in /* | .. | ../* | */.. | */../*) _H_KIND_ERROR="dep_${kind}_dir is outside the worktree"; return ;; esac
      for part in dir inputs tool install; do
        declare -F "dep_${kind}_$part" >/dev/null || { _H_KIND_ERROR="dep_${kind}_$part is not defined"; return; }
      done
      case " $_H_KINDS " in *" $kind "*) ;; *) _H_KINDS="${_H_KINDS:+$_H_KINDS }$kind" ;; esac
    done
  done
}

# --- fingerprint and state ----------------------------------------------------------------------------------------------------

_H_SHA=""
if command -v sha256sum >/dev/null 2>&1; then _H_SHA="sha256sum"
elif command -v shasum >/dev/null 2>&1; then _H_SHA="shasum -a 256"; fi
_h_sha() { [ -n "$_H_SHA" ] && $_H_SHA | cut -c1-64; }

# _h_extra_inputs: expand HARNESS_INPUTS (files, directories or quoted globs, relative to the root).
_h_extra_inputs() {
  local entry list
  for entry in ${HARNESS_INPUTS[@]+"${HARNESS_INPUTS[@]}"}; do
    if [ -d "$entry" ] || { [ ! -e "$entry" ] && [ "$entry" != "${entry//[*?]/}" ]; }; then
      list="$(git -c core.quotePath=false ls-files -co --exclude-standard -- "$entry" 2>/dev/null)"
      [ -n "$list" ] || list="$(find "$entry" -type f -print 2>/dev/null)" # ignored files, or no git
      printf '%s\n' "${list:-$entry}"
    else printf '%s\n' "$entry"; fi
  done
}

# _h_hash_files: hash the files named on stdin; environment files are never read.
_h_hash_files() {
  local path files
  files=()
  while IFS= read -r path; do
    case "${path##*/}" in
      .env.example | .env.sample | .env.template) ;;
      .env | .env.* | .dev.vars | .dev.vars.*) continue ;;
    esac
    if [ -f "$path" ]; then files[${#files[@]}]="$path"; else printf 'absent %s\n' "$path"; fi
  done
  # shellcheck disable=SC2086 # two words on macOS
  [ "${#files[@]}" -eq 0 ] || printf '%s\0' "${files[@]}" | LC_ALL=C xargs -0 $_H_SHA
}

# _h_fingerprint <kind>: everything that is known before the install.
_h_fingerprint() {
  local runtime=""
  if declare -F "dep_$1_runtime" >/dev/null; then runtime="$("dep_$1_runtime" 2>/dev/null)" || return 1; fi
  {
    printf 'kind %s\nroot %s\nos %s\nruntime %s\n' "$1" "$_H_ROOT" "$(uname -sm)" "$runtime"
    { "dep_$1_inputs" && _h_extra_inputs; } | LC_ALL=C sort -u | _h_hash_files
  } | _h_sha
}

# _h_marker <kind> <fingerprint>: marker value. Adds what only the installed environment can tell, such as its interpreter version.
_h_marker() {
  local env=""
  if declare -F "dep_$1_env" >/dev/null; then env="$("dep_$1_env" 2>/dev/null)" || return 1; fi
  printf '%s\n%s\n' "$2" "$env" | _h_sha
}

_h_absent_outputs() { # one per line; fails when there are none
  local path rc=1
  for path in ${HARNESS_GENERATED[@]+"${HARNESS_GENERATED[@]}"}; do
    [ -e "$path" ] || { printf '%s\n' "$path"; rc=0; }
  done
  return "$rc"
}

_h_symlink() { # print the first symlink among a path and its parents
  local path="$1"
  while [ ! -L "$path" ]; do case "$path" in */*) path="${path%/*}" ;; *) return 1 ;; esac; done
  printf '%s\n' "$path"
}

# _h_state <kind>: set _H_STATE and _H_WHY. Marker: fingerprint on line 1, package manager version on line 2.
_h_state() {
  local dir link want have="" version=""
  dir="$("dep_$1_dir")"
  if link="$(_h_symlink "$dir")"; then _H_STATE="not isolated" _H_WHY="$link is a symlink; remove the link, then run ./init.sh"; return; fi
  if [ ! -d "$dir" ]; then _H_STATE=missing _H_WHY="$dir does not exist; run ./init.sh"; return; fi
  if [ ! -e "$dir/.harness-ready" ]; then _H_STATE=unconfirmed _H_WHY="$dir was not completed by init.sh; run ./init.sh"; return; fi
  _H_STATE=stale
  if _h_absent_outputs >/dev/null; then _H_WHY="a generated output is absent; run ./init.sh"; return; fi
  if ! { want="$(_h_fingerprint "$1")" && want="$(_h_marker "$1" "$want")"; }; then
    _H_WHY="its inputs or runtime version cannot be read; run ./init.sh"
    [ "$_H_MODE" != check ] || _H_WHY="$_H_WHY (--check does not run a version manager that installs on demand)"
    return
  fi
  { IFS= read -r have && IFS= read -r version; } 2>/dev/null <"$dir/.harness-ready"
  if [ "$have" != "$want" ] || [ -z "$version" ]; then
    _H_WHY="inputs changed or the last initialization did not finish; run ./init.sh"; return
  fi
  if declare -F "dep_$1_version" >/dev/null && ! { declare -F "dep_$1_pinned" >/dev/null && "dep_$1_pinned"; }; then
    if [ "$_H_MODE" = check ]; then
      _H_STATE=unverified _H_WHY="inputs match, but its version is not pinned and --check does not query it"; return
    elif [ "$(_h_version "$1")" != "$version" ]; then _H_WHY="the package manager version changed; run ./init.sh"; return; fi
  fi
  _H_STATE=ready _H_WHY=ready
}
_h_version() { # first line of dep_<kind>_version; "-" for a kind without one
  local version
  if ! declare -F "dep_$1_version" >/dev/null; then echo -; return; fi
  version="$("dep_$1_version" 2>/dev/null)" && [ -n "$version" ] && printf '%s\n' "${version%%"$_H_NL"*}"
}

# _h_environment: report every kind. Returns 3 when verification cannot rely on the environment.
_h_environment() {
  local kind path blocked=0 bad="NOT RUN"
  [ "$_H_MODE" != check ] || bad=WARN
  if [ -n "$_H_KIND_ERROR" ]; then result "$bad" environment "$_H_KIND_ERROR"; return 3; fi
  while IFS= read -r path; do
    result "$bad" "$path" "declared generated output is absent; run ./init.sh"; blocked=3
  done < <(_h_absent_outputs)
  for kind in $_H_KINDS; do
    _h_state "$kind"
    case "$_H_STATE" in
      ready) result PASS "$kind environment" ready ;;
      unverified) result WARN "$kind environment" "$_H_STATE: $_H_WHY" ;;
      unconfirmed)
        if [ "$_H_MODE" != check ] && [ "${HARNESS_EXTERNAL_ENV:-}" = 1 ]; then
          result WARN "$kind environment" "unconfirmed, accepted because the caller set HARNESS_EXTERNAL_ENV=1"
        else result "$bad" "$kind environment" "$_H_STATE: $_H_WHY"; blocked=3; fi ;;
      *) result "$bad" "$kind environment" "$_H_STATE: $_H_WHY"; blocked=3 ;;
    esac
  done
  if [ -z "$_H_KINDS" ] && [ "$_H_MODE" = check ] && [ "$blocked" -eq 0 ]; then
    if [ "${#HARNESS_GENERATED[@]}" -gt 0 ]; then result PASS environment ready; else result SKIP environment "none needed"; fi
  fi
  return "$blocked"
}

# require_env: for added modes that need the environment: "require_env || return".
require_env() { _h_environment; }

# --- structure ------------------------------------------------------------------------------------------------------------------

# _h_core_status <file>: intact, modified, malformed or unmanaged (HS-TPL-2, HS-TPL-3).
_h_core_status() {
  local want have
  want="$(LC_ALL=C awk '
    /^[ \t]*# >>> firstsun-harness core/ { o++; ol = NR; if ($0 ~ /^# >>> firstsun-harness core [a-z0-9]+(-[a-z0-9]+)*@[0-9]+\.[0-9]+\.[0-9]+ sha256:[0-9a-f]+ >>>$/) h = substr($6, 8) }
    /^[ \t]*# <<< firstsun-harness core/ { c++; cl = NR; if ($0 != "# <<< firstsun-harness core <<<") bad = 1 }
    END { if (!o && !c) print "unmanaged"; else if (o != 1 || c != 1 || bad || cl < ol || length(h) != 64) print "malformed"; else print h }' "$1")"
  case "$want" in unmanaged | malformed) echo "$want"; return ;; esac
  have="$(LC_ALL=C awk '/^# <<< firstsun-harness core/ { exit } on { print } /^# >>> firstsun-harness core/ { on = 1 }' "$1" | _h_sha)"
  if [ -z "$have" ]; then echo unknown; elif [ "$have" = "$want" ]; then echo intact; else echo modified; fi
}

_h_identity() { awk '/^# >>> firstsun-harness core/ { print $5; exit }' "$_H_SELF"; } # <template ID>@<version>

_h_structure() {
  local path meta fails="$_H_FAILS" required=0 links=0
  case "$(_h_core_status "$_H_SELF")" in
    intact) ;;
    modified) result WARN init.sh "managed core was modified locally; move the change into the repository section" ;;
    malformed) result FAIL init.sh "managed core markers are malformed; restore them from the template" ;;
    unmanaged) result WARN init.sh "managed core has no markers, so it cannot be updated" ;;
    *) result WARN init.sh "managed core was not checked: sha256sum or shasum not found" ;;
  esac
  for path in ${HARNESS_REQUIRED[@]+"${HARNESS_REQUIRED[@]}"}; do
    required=$((required + 1))
    require_path "$path"
  done
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    while IFS= read -r -d '' meta; do
      case "$meta" in 120000*) ;; *) continue ;; esac
      path="${meta#*"$_H_TAB"}" links=$((links + 1))
      if [ -L "$path" ] && [ ! -e "$path" ]; then result FAIL "$path" "tracked symlink is broken"; fi
    done < <(git ls-files -s -z)
  else result WARN symlinks "not checked: git not found or not a work tree"; fi
  _h_hook repo_check
  [ "$_H_FAILS" -gt "$fails" ] || result PASS structure "$required required paths, $links tracked symlinks, core $(_h_identity)"
}

# _h_pin <pin file> <actual version> <name>
_h_pin() {
  local pin="" actual="${2#v}"
  [ -f "$1" ] || return 0
  IFS=' ' read -r pin <"$1"
  pin="${pin%"$_H_CR"}" pin="${pin#v}"
  case "$pin" in "" | *[!0-9.]*) return 0 ;; esac # an alias such as lts/*
  case "$actual." in "$pin".*) ;; *) result WARN "$3" "version ${actual:-unknown} differs from $pin in $1" ;; esac
}

_h_pins() {
  local version
  case " $_H_KINDS " in *" pnpm "* | *" npm "*)
    if version="$(_h_node_version 2>/dev/null)"; then _h_pin .nvmrc "$version" node; _h_pin .node-version "$version" node; fi ;;
  esac
  case " $_H_KINDS " in *" uv "*)
    if version="$(dep_uv_env 2>/dev/null)"; then _h_pin .python-version "$version" python; fi ;;
  esac
}

# --- modes ----------------------------------------------------------------------------------------------------------------------

_h_check() {
  local kind tool entry
  _h_structure
  for entry in ${HARNESS_LOCAL_FILES[@]+"${HARNESS_LOCAL_FILES[@]}"}; do # "<file>:<example or documentation>"
    [ -e "${entry%%:*}" ] || result WARN "${entry%%:*}" "absent; see ${entry#*:}"
  done
  for kind in $_H_KINDS; do
    for tool in $("dep_${kind}_tool"); do
      command -v "$tool" >/dev/null 2>&1 || result WARN "$tool" "not found; install it before running ./init.sh"
    done
  done
  _h_environment
  _h_pins
}

# _h_put <directory> <value>: write a marker atomically. _h_invalidate: make the state stale in every existing directory.
_h_put() { printf '%s\n' "$2" >"$1/.harness-ready.tmp" && mv -f "$1/.harness-ready.tmp" "$1/.harness-ready"; }
_h_invalidate() {
  local kind dir rc=0
  for kind in $_H_KINDS; do
    dir="$("dep_${kind}_dir")"
    if [ -d "$dir" ] && ! _h_symlink "$dir" >/dev/null; then _h_put "$dir" invalid || rc=1; fi
  done
  return "$rc"
}

_h_init() {
  local kind tool reason absent value version dir todo="" i=0 before prints
  prints=()
  if [ -n "$_H_KIND_ERROR" ]; then result FAIL environment "$_H_KIND_ERROR"; return; fi
  absent="$(_h_absent_outputs)"
  if [ -z "$_H_KINDS" ] && [ "${#HARNESS_GENERATED[@]}" -eq 0 ]; then
    result SKIP environment "this repository needs none; use ./init.sh --verify or --full to run checks"; return
  fi
  for kind in $_H_KINDS; do
    _h_state "$kind"
    [ "$_H_STATE" != "not isolated" ] || result FAIL "$kind environment" "$_H_STATE: $_H_WHY"
    [ "$_H_STATE" = ready ] || todo="$todo $kind"
  done
  [ "$_H_FAILS" -eq 0 ] || return
  if [ -z "$todo" ] && [ -z "$absent" ]; then
    result PASS environment "ready, nothing to do"; _h_pins; return
  fi

  for kind in $todo; do
    before="$_H_BLOCKED"
    for tool in $("dep_${kind}_tool"); do
      command -v "$tool" >/dev/null 2>&1 || result "NOT RUN" "$kind install" "$tool not found; install it"
    done
    if [ "$_H_BLOCKED" -eq "$before" ] && declare -F "dep_${kind}_prereq" >/dev/null; then
      reason="$("dep_${kind}_prereq" 2>/dev/null)" # prints its own reason; returns 3 when blocked
      case $? in 0) ;; 3) result "NOT RUN" "$kind install" "$reason" ;; *) result FAIL "$kind install" "$reason" ;; esac
    fi
  done
  if [ -z "$_H_SHA" ]; then result "NOT RUN" environment "sha256sum or shasum not found; install one"; fi
  [ $((_H_FAILS + _H_BLOCKED)) -eq 0 ] || return
  for kind in $_H_KINDS; do
    value="$(_h_fingerprint "$kind")" || { result FAIL "$kind environment" "its inputs cannot be read"; return; }
    prints[${#prints[@]}]="$value"
  done

  _H_INSTALLING=1 # from here on, the exit trap leaves invalid markers unless initialization completes
  _h_invalidate || { result FAIL environment "cannot write to a dependency directory"; return; }
  for kind in $todo; do run "$kind install" "dep_${kind}_install" || return; done
  _h_hook repo_generate
  [ $((_H_FAILS + _H_BLOCKED)) -eq 0 ] || return
  while IFS= read -r absent; do result FAIL "$absent" "declared as generated, but repo_generate did not create it"; done < <(_h_absent_outputs)
  [ "$_H_FAILS" -eq 0 ] || return
  for kind in $_H_KINDS; do
    dir="$("dep_${kind}_dir")"
    if ! { mkdir -p "$dir" && value="$(_h_marker "$kind" "${prints[$i]}")" && version="$(_h_version "$kind")" &&
      _h_put "$dir" "$value$_H_NL$version"; }; then
      result FAIL "$kind environment" "cannot confirm $dir or read the package manager version"; return
    fi
    i=$((i + 1))
  done
  _H_INSTALLING=0
  result PASS environment "initialized"
  for kind in $_H_KINDS; do
    _h_state "$kind"
    [ "$_H_STATE" = ready ] || result WARN "$kind environment" "$_H_STATE again: an input changed during initialization"
  done
  _h_pins
}

_h_verify() { # _h_verify <scope...>
  local scope
  _h_structure
  _h_environment || return
  if [ $# -eq 0 ]; then _h_gate repo_verify; fi
  for scope in "$@"; do _h_gate repo_verify "$scope"; done
  if [ "$_H_MODE" = verify ]; then _h_uncovered "$@"; return; fi
  if declare -F repo_full >/dev/null; then _h_gate repo_full; else result SKIP full "no gates beyond --verify"; fi
}

_h_uncovered() { # _h_uncovered <scope...>: name the gates of --full that this --verify did not run (HS-OUT-2)
  local scope missing=""
  if [ $# -gt 0 ]; then
    for scope in ${HARNESS_SCOPES:-}; do case " $* " in *" $scope "*) ;; *) missing="$missing, $scope" ;; esac; done
  fi
  if declare -F repo_full >/dev/null; then missing="$missing, the gates only --full has"; fi
  [ -z "$missing" ] || result SKIP "other gates" "not run: ${missing#, }; run ./init.sh --full before calling the change complete"
}

_h_usage() {
  local entry
  printf '%s\n' "Usage: ./init.sh [mode]" "" \
    "  (none)                Initialize the environment if it is not ready" \
    "  --check               Read-only structural and readiness report" \
    "  --verify [scope...]   Cheap checks" \
    "  --full                Every gate of this repository" \
    "  -h, --help            This text"
  for entry in ${HARNESS_FLAGS[@]+"${HARNESS_FLAGS[@]}"}; do printf '  %-21s %s\n' "${entry%% *}" "${entry#* }"; done
  printf '%s\n' "" "Scopes: ${HARNESS_SCOPES:-none} (default: ${HARNESS_DEFAULT_SCOPES:-${HARNESS_SCOPES:-all checks}})" \
    "HARNESS_OFFLINE=1 asks every tool to work offline; this is cooperative, not network isolation" \
    "HARNESS_EXTERNAL_ENV=1 (CI, on this step only) attests that a lockfile-frozen install completed in the same job" \
    "HARNESS_VERBOSE=1 always shows the output of ordinary checks; output that may hold secrets is never shown" \
    "Exit codes: 0 success, 1 failed, 2 usage error, 3 blocked by a missing or stale prerequisite (not success)" \
    "Harness Standard $_H_SPEC, template $(_h_identity)"
}

_h_usage_error() { printf 'init.sh: %s\nRun ./init.sh --help for usage.\n' "$1" >&2; _H_DONE=1; exit 2; }

_h_on_exit() {
  local rc=$?
  trap - EXIT
  trap '' HUP INT PIPE TERM
  if [ -n "$_H_LOG" ]; then
    [ "$_H_LOG_SHOWN" = 0 ] || _h_show_log 2>/dev/null
    rm -f "$_H_LOG"
  fi
  [ "$_H_INSTALLING" -eq 0 ] || _h_invalidate
  if [ "$_H_DONE" -eq 0 ]; then printf 'FAIL init.sh: stopped before finishing%s; reproduce: %s\n' "${_H_LABEL:+, during $_H_LABEL}" "$_H_AGAIN" 2>/dev/null >&3; rc=1; fi
  exit "$rc"
}

_h_main() {
  local arg entry flag=""
  local -a scopes
  scopes=()
  if [ -z "${HARNESS_GENERATED+set}" ]; then HARNESS_GENERATED=(); fi
  exec 3>&1 # results go here; hooks run with their own output discarded
  trap _h_on_exit EXIT
  trap 'exit 1' HUP INT PIPE TERM
  for arg in "$@"; do
    case "$arg" in
      --check | --verify | --full | --help | -h)
        [ -z "$_H_MODE" ] || _h_usage_error "$arg cannot be combined with another mode"
        _H_MODE="${arg#--}" ;;
      -*)
        for entry in ${HARNESS_FLAGS[@]+"${HARNESS_FLAGS[@]}"}; do [ "${entry%% *}" != "$arg" ] || flag="$arg"; done
        [ "$flag" = "$arg" ] || _h_usage_error "unknown option $arg"
        [ -z "$_H_MODE" ] || _h_usage_error "$arg cannot be combined with another mode"
        _H_MODE=flag ;;
      *)
        [ "$_H_MODE" = verify ] || _h_usage_error "unexpected argument '$arg'"
        case "$arg" in *[!A-Za-z0-9_-]* | "") _h_usage_error "invalid scope '$arg'" ;; esac
        case " ${HARNESS_SCOPES:-} " in *" $arg "*) ;; *) _h_usage_error "unknown scope '$arg'" ;; esac
        scopes[${#scopes[@]}]="$arg" ;;
    esac
  done
  _H_ROOT="$(CDPATH='' cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)" && cd "$_H_ROOT" || exit 1
  _H_SELF="$_H_ROOT/${BASH_SOURCE[0]##*/}"
  if [ "$_H_MODE" = help ] || [ "$_H_MODE" = -h ]; then _h_usage; _H_DONE=1; exit 0; fi

  exec </dev/null # nothing may wait for input
  case "$_H_MODE" in "") ;; flag) _H_AGAIN="./init.sh $flag" ;; *) _H_AGAIN="./init.sh --$_H_MODE${scopes[*]+ ${scopes[*]}}" ;; esac
  export GIT_OPTIONAL_LOCKS=0 COREPACK_ENABLE_DOWNLOAD_PROMPT=0 UV_PYTHON_DOWNLOADS=never UV_PROJECT_ENVIRONMENT=.venv
  export MISE_NOT_FOUND_AUTO_INSTALL=false MISE_EXEC_AUTO_INSTALL=false PROTO_AUTO_INSTALL=false TFENV_AUTO_INSTALL=false
  if [ "${HARNESS_OFFLINE:-}" = 1 ]; then export COREPACK_ENABLE_NETWORK=0 UV_OFFLINE=1 npm_config_offline=true pnpm_config_offline=true; fi
  # Verification must not install: uv run and newer pnpm run would otherwise synchronize first.
  if [ -n "$_H_MODE" ]; then export UV_NO_SYNC=1 pnpm_config_verify_deps_before_run=false; fi
  _h_kinds

  case "$_H_MODE" in
    "") _h_init ;;
    check) _h_check ;;
    verify)
      [ "${#scopes[@]}" -gt 0 ] || for arg in ${HARNESS_DEFAULT_SCOPES:-${HARNESS_SCOPES:-}}; do scopes[${#scopes[@]}]="$arg"; done
      _h_verify ${scopes[@]+"${scopes[@]}"} ;;
    full) for arg in ${HARNESS_SCOPES:-}; do scopes[${#scopes[@]}]="$arg"; done; _h_verify ${scopes[@]+"${scopes[@]}"} ;;
    flag) arg="${flag#--}"; _h_gate "repo_flag_${arg//-/_}" ;;
  esac
  _H_DONE=1
  if [ "$_H_FAILS" -gt 0 ]; then exit 1; elif [ "$_H_BLOCKED" -gt 0 ]; then exit 3; fi
  exit 0
}

_h_main "$@"
# <<< firstsun-harness core <<<
