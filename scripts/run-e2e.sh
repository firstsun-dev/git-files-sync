#!/usr/bin/env bash
# Thin local-dev orchestration around scripts/e2e-harness.sh: provision the
# isolated branch/container, seed a baseline fixture, run the provider's
# vitest suites, then clean up (even on failure). CI calls this same script
# (see .github/workflows/ci.yml), so the suite list lives in exactly one
# place: scripts/e2e-suites.txt. Add a new shared suite there and both local
# and CI pick it up; this script's own forward/reverse checks below fail the
# run if a suite file isn't registered (or a manifest entry doesn't exist).
set -euo pipefail

provider=""
tier="auto"
shard="${E2E_SHARD:-}"
list_suites=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --provider) provider="$2"; shift 2 ;;
        --provider=*) provider="${1#*=}"; shift ;;
        --tier) tier="$2"; shift 2 ;;
        --tier=*) tier="${1#*=}"; shift ;;
        --shard) shard="$2"; shift 2 ;;
        --shard=*) shard="${1#*=}"; shift ;;
        --list-suites) list_suites=1; shift ;;
        *) shift ;;
    esac
done
if [ -z "$provider" ]; then
    echo "Usage: pnpm run test:e2e -- --provider <github|gitlab|gitea> [--tier core|full|auto] [--shard <index>/<total>] [--list-suites]" >&2
    exit 1
fi

if [ "$tier" = "auto" ]; then
    if [ "${GITHUB_ACTIONS:-}" != "true" ]; then
        tier="full"
    elif [ "$provider" = "github" ] && { [ "${GITHUB_REF_NAME:-}" = "main" ] || [ "${GITHUB_REF_NAME:-}" = "master" ] || [ "${GITHUB_EVENT_NAME:-}" = "schedule" ] || [ "${GITHUB_EVENT_NAME:-}" = "workflow_dispatch" ]; }; then
        tier="full"
    else
        tier="core"
    fi
fi
if [ "$tier" != "core" ] && [ "$tier" != "full" ]; then
    echo "Invalid E2E tier: $tier (expected core|full|auto)" >&2
    exit 1
fi

shard_index=0
shard_total=0
if [ -n "$shard" ]; then
    if [[ ! "$shard" =~ ^[1-9][0-9]*/[1-9][0-9]*$ ]]; then
        echo "Invalid E2E shard: $shard (expected <index>/<total>, e.g. 1/2)" >&2
        exit 1
    fi
    shard_index="${shard%/*}"
    shard_total="${shard#*/}"
    if (( shard_index < 1 || shard_index > shard_total )); then
        echo "Invalid E2E shard: $shard (index must be between 1 and total)" >&2
        exit 1
    fi
fi

# Suite manifest: scripts/e2e-suites.txt (single source of truth). ${provider}
# expands to the active provider's contract suite; the rest are shared suites.
# `|| [ -n "$line" ]` keeps the last line even without a trailing newline.
# Validated before provisioning so manifest/shard errors fail immediately
# without allocating remote branches or containers.
PROVIDERS=(github gitlab gitea)
manifest_has_dynamic=0
SHARED_SUITES=()
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|\#*) continue;; esac
    if [[ "$line" == *'${provider}'* ]]; then
        manifest_has_dynamic=1
        continue
    fi
    SHARED_SUITES+=("$line")
done < scripts/e2e-suites.txt

if [ "$manifest_has_dynamic" -ne 1 ]; then
    echo "scripts/e2e-suites.txt is missing a \${provider} line -- provider-specific suites (github/gitlab/gitea) would not run." >&2
    exit 1
fi

SUITES=("e2e-tests/provider/suites/${provider}.e2e.test.ts" "${SHARED_SUITES[@]}")

# Forward check: every manifest entry (after ${provider} expansion) must
# exist on disk -- catches a typo'd or deleted suite path in the manifest.
for suite in "${SUITES[@]}"; do
    if [[ ! -f "$suite" ]]; then
        echo "E2E suite not found: $suite" >&2
        exit 1
    fi
done

# Reverse check: every e2e-tests/provider/suites/*.e2e.test.ts file on disk must be either a
# known provider suite (github/gitlab/gitea -- covered by the ${provider}
# line regardless of which provider this run targets) or a shared suite
# explicitly registered in the manifest. Catches a new suite file added
# without wiring it into scripts/e2e-suites.txt, which would otherwise pass
# CI without ever running (the exact "fake green" this guards against).
is_shared_suite() {
    local candidate="$1" s
    for s in "${SHARED_SUITES[@]}"; do
        [[ "$s" == "$candidate" ]] && return 0
    done
    return 1
}
unregistered=()
for file in e2e-tests/provider/suites/*.e2e.test.ts; do
    [ -e "$file" ] || continue
    base="$(basename "$file" .e2e.test.ts)"
    is_known_provider=0
    for p in "${PROVIDERS[@]}"; do
        [ "$base" = "$p" ] && is_known_provider=1 && break
    done
    [ "$is_known_provider" -eq 1 ] && continue
    is_shared_suite "$file" || unregistered+=("$file")
done
if [ "${#unregistered[@]}" -gt 0 ]; then
    echo "Unregistered E2E suite file(s) -- add to scripts/e2e-suites.txt:" >&2
    printf '  %s\n' "${unregistered[@]}" >&2
    exit 1
fi

# Deterministic round-robin sharding over the full manifest list so every suite
# runs in exactly one shard, newly registered suites are automatically assigned
# without touching ci.yml, and 1/2 + 2/2 stay balanced in wall-clock time.
SELECTED_SUITES=()
if [ -n "$shard" ]; then
    for idx in "${!SUITES[@]}"; do
        if (( idx % shard_total == shard_index - 1 )); then
            SELECTED_SUITES+=("${SUITES[$idx]}")
        fi
    done
    if [ "${#SELECTED_SUITES[@]}" -eq 0 ]; then
        echo "No E2E suites assigned to shard $shard (total suites: ${#SUITES[@]})" >&2
        exit 1
    fi
else
    SELECTED_SUITES=("${SUITES[@]}")
fi

if [ "$list_suites" -eq 1 ]; then
    printf '%s\n' "${SELECTED_SUITES[@]}"
    exit 0
fi

export E2E_PROVIDER="$provider"
export E2E_TIER="$tier"
if [ -n "$shard" ]; then
    export E2E_SHARD="$shard"
else
    unset E2E_SHARD
fi
created_workdir=0
if [ -z "${E2E_WORKDIR:-}" ]; then
    E2E_WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/gfs-e2e-${provider}.XXXXXX")
    created_workdir=1
fi
export E2E_WORKDIR

cleanup() {
    scripts/e2e-harness.sh cleanup || true
    if [ "$created_workdir" -eq 1 ] \
        && [[ ! "${E2E_KEEP_BRANCH:-}" =~ ^(1|true)$ ]]; then
        case "$E2E_WORKDIR" in
            "${TMPDIR:-/tmp}/gfs-e2e-${provider}."*) rm -rf -- "$E2E_WORKDIR" ;;
        esac
    fi
}
trap cleanup EXIT

reset_retry_state() {
    local repo_dir="$E2E_WORKDIR/repo"
    rm -rf -- "$repo_dir"
    rm -f -- "$E2E_WORKDIR/e2e.env" "$E2E_WORKDIR/e2e.secrets.env"
    echo "[run-e2e] Reset local state for retry attempt" >&2
}

reset_retry_state

scripts/e2e-harness.sh provision
# Credentials/run-state provision resolved (E2E_TEST_BRANCH, and -- gitea
# only -- the generated container token) live in $E2E_WORKDIR, written by a
# separate child process; load them into this shell before the vitest step
# needs them.
# shellcheck disable=SC1091
set -a; source "$E2E_WORKDIR/e2e.env"; [ -f "$E2E_WORKDIR/e2e.secrets.env" ] && source "$E2E_WORKDIR/e2e.secrets.env"; set +a

scripts/e2e-harness.sh seed

echo "[run-e2e] tier=$E2E_TIER provider=$E2E_PROVIDER shard=${E2E_SHARD:-all}" >&2
echo "[run-e2e] running suites: ${SELECTED_SUITES[*]}" >&2

# vitest.e2e.config.ts's `include` matches every e2e-tests/provider/suites/*.e2e.test.ts, so
# the other two providers' suites would also try to run (and fail on missing
# credentials) if not explicitly limited to this list. source-control-flows
# gates its Extended scenarios to GitHub only (and 1000-file stress to
# E2E_STRESS=1) in-file.
pnpm exec vitest run -c vitest.e2e.config.ts "${SELECTED_SUITES[@]}"
