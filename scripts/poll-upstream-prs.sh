#!/bin/bash
#
# poll-upstream-prs.sh
#
# Poll open upstream monorepo PRs and open or refresh one downstream main PR
# per upstream PR. The actual bridge work is done by
# create-downstream-main-pr.sh; this script only discovers work, skips PRs that
# are already synced, and closes downstream PRs whose upstream PR was closed
# without merging.
#
# The downstream PR body carries the sync state:
#   <!-- upstream-sync: pr=<N> head=<sha> -->
# A poll is a no-op while that marker matches the upstream head SHA.
#
# Usage:
#   poll-upstream-prs.sh [options]
#
# Options:
#   --upstream-repo OWNER/REPO    Source repo (default: k8snetworkplumbingwg/ptp-operator)
#   --downstream-repo OWNER/REPO  Target repo (default: openshift/ptp-network-operator)
#   --fork-owner OWNER            Fork that receives topic branches (default: ptp-monorepo-sync-bot)
#   --pr N                        Poll only upstream PR N
#   --max-prs N                   Maximum open upstream PRs to process (default: 20)
#   --dry-run                     Print plans and skip all writes
#   -h, --help                    Show this help message
#
# Environment:
#   READ_TOKEN        Token for polling reads (default: GH_TOKEN)
#   GH_TOKEN          push-prs App installation token for downstream PR writes
#   PUSH_PRS_TOKEN    Overrides GH_TOKEN for downstream PR writes
#   PUSH_FORKS_TOKEN  push-forks App installation token (required unless --dry-run)
#
# The script runs from a trusted checkout of the downstream repository and adds
# an "upstream-poll" remote to fetch the PR commits. It never checks out or
# executes the PR code.

set -euo pipefail

export GH_PAGER=cat
export GIT_PAGER=cat

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BRIDGE="${SCRIPT_DIR}/create-downstream-main-pr.sh"
UPSTREAM_REMOTE="upstream-poll"

UPSTREAM_REPO="${UPSTREAM_MONOREPO_REPO:-k8snetworkplumbingwg/ptp-operator}"
DOWNSTREAM_REPO="${DOWNSTREAM_MONOREPO_REPO:-openshift/ptp-network-operator}"
FORK_OWNER="${SYNC_BOT_FORK_OWNER:-ptp-monorepo-sync-bot}"
MAX_PRS=20
ONLY_PR=""
DRY_RUN=false

READ_TOKEN="${READ_TOKEN:-${GH_TOKEN:-}}"
PUSH_PRS_TOKEN="${PUSH_PRS_TOKEN:-${GH_TOKEN:-}}"
PUSH_FORKS_TOKEN="${PUSH_FORKS_TOKEN:-}"

usage() {
    sed -n '3,35p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
    echo "Error: $*" >&2
    exit 1
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --upstream-repo)
            [ $# -ge 2 ] || die "--upstream-repo requires an argument"
            UPSTREAM_REPO="$2"
            shift 2
            ;;
        --downstream-repo)
            [ $# -ge 2 ] || die "--downstream-repo requires an argument"
            DOWNSTREAM_REPO="$2"
            shift 2
            ;;
        --fork-owner)
            [ $# -ge 2 ] || die "--fork-owner requires an argument"
            FORK_OWNER="$2"
            shift 2
            ;;
        --pr)
            [ $# -ge 2 ] || die "--pr requires an argument"
            ONLY_PR="$2"
            shift 2
            ;;
        --max-prs)
            [ $# -ge 2 ] || die "--max-prs requires an argument"
            MAX_PRS="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown argument: $1"
            ;;
    esac
done

case "$MAX_PRS" in
    ''|*[!0-9]*) die "--max-prs must be a number" ;;
esac
if [ -n "$ONLY_PR" ]; then
    case "$ONLY_PR" in
        *[!0-9]*) die "--pr must be a number" ;;
    esac
fi

need_cmd git
need_cmd gh
need_cmd jq
[ -x "$BRIDGE" ] || die "Bridge script not found or not executable: $BRIDGE"

[ -n "$READ_TOKEN" ] || die "READ_TOKEN (or GH_TOKEN) is required for polling reads"
if [ "$DRY_RUN" != true ]; then
    [ -n "$PUSH_PRS_TOKEN" ] || die "PUSH_PRS_TOKEN (or GH_TOKEN) is required for PR writes"
    [ -n "$PUSH_FORKS_TOKEN" ] || die "PUSH_FORKS_TOKEN is required (push-forks App installation token)"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
: > "$TMP_DIR/synced"
: > "$TMP_DIR/skipped"
: > "$TMP_DIR/closed"
: > "$TMP_DIR/failed"

read_api() {
    GH_TOKEN="$READ_TOKEN" gh api "$@"
}

write_api() {
    GH_TOKEN="$PUSH_PRS_TOKEN" gh api "$@"
}

record() {
    local bucket="$1"
    local line="$2"
    printf '%s\n' "$line" >> "$TMP_DIR/$bucket"
    echo "  $bucket: $line"
}

marker_for() {
    printf '<!-- upstream-sync: pr=%s head=%s -->' "$1" "$2"
}

one_line() {
    printf '%s' "$1" | tr '\n\r' '  '
}

ensure_upstream_remote() {
    local url="https://github.com/${UPSTREAM_REPO}.git"
    if git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1; then
        git remote set-url "$UPSTREAM_REMOTE" "$url"
    else
        git remote add "$UPSTREAM_REMOTE" "$url"
    fi
}

# List open downstream PRs and close the ones whose upstream PR was closed
# without merging. Only runs for a full poll (not --pr).
reconcile_closed_upstream_prs() {
    local open_json="$TMP_DIR/downstream-open.json"
    local rows="$TMP_DIR/downstream-open.tsv"
    local ds_num ref owner up_num upstream_json state merged

    read_api --paginate --slurp -X GET "repos/${DOWNSTREAM_REPO}/pulls" \
        -f state=open -f per_page=100 \
        | jq 'add // []' > "$open_json"

    jq -r '.[]
        | select(.head.ref | startswith("sync/upstream-main-pr-"))
        | [.number, .head.ref, (.head.repo.owner.login // "")] | @tsv' \
        "$open_json" > "$rows"

    while IFS=$'\t' read -r ds_num ref owner; do
        [ -n "$ds_num" ] || continue
        [ "$owner" = "$FORK_OWNER" ] || continue
        up_num="${ref##*-}"

        upstream_json="$TMP_DIR/upstream-pr-${up_num}.json"
        if ! read_api -X GET "repos/${UPSTREAM_REPO}/pulls/${up_num}" \
            > "$upstream_json" 2>/dev/null; then
            echo "  skip downstream #${ds_num}: upstream PR #${up_num} not found"
            continue
        fi

        state="$(jq -r '.state // ""' "$upstream_json")"
        merged="$(jq -r '.merged // false' "$upstream_json")"
        if [ "$state" != "closed" ] || [ "$merged" = "true" ]; then
            continue
        fi

        if [ "$DRY_RUN" = true ]; then
            record closed "[dry-run] downstream #${ds_num} (upstream #${up_num} closed unmerged)"
            continue
        fi

        if ! write_api -X POST "repos/${DOWNSTREAM_REPO}/issues/${ds_num}/comments" \
            -f body="Upstream PR #${up_num} was closed without merging, so this downstream PR is closed too." \
            >/dev/null; then
            record failed "downstream #${ds_num}: could not comment before closing"
            continue
        fi
        if ! write_api -X PATCH "repos/${DOWNSTREAM_REPO}/pulls/${ds_num}" \
            -f state=closed >/dev/null; then
            record failed "downstream #${ds_num}: could not close PR"
            continue
        fi
        record closed "downstream #${ds_num} (upstream #${up_num} closed unmerged)"
    done < "$rows"
}

# process_pr <number> <head_sha> <base_sha> <title>
process_pr() {
    local num="$1" head_sha="$2" base_sha="$3" title="$4"
    local marker open_json closed_json open_num body merged_url merged_body
    local range patch_title

    marker="$(marker_for "$num" "$head_sha")"

    open_json="$TMP_DIR/ds-pr-${num}-open.json"
    read_api -X GET "repos/${DOWNSTREAM_REPO}/pulls" \
        -f state=open -f head="${FORK_OWNER}:sync/upstream-main-pr-${num}" \
        -f per_page=10 > "$open_json"
    open_num="$(jq -r '.[0].number // empty' "$open_json")"

    if [ -n "$open_num" ]; then
        body="$(jq -r '.[0].body // ""' "$open_json")"
        case "$body" in
            *"$marker"*)
                record skipped "#${num} downstream #${open_num} already at ${head_sha:0:12}"
                return 0
                ;;
        esac
        echo "  sync #${num}: refreshing downstream #${open_num} (${head_sha:0:12})"
    else
        closed_json="$TMP_DIR/ds-pr-${num}-closed.json"
        read_api -X GET "repos/${DOWNSTREAM_REPO}/pulls" \
            -f state=closed -f head="${FORK_OWNER}:sync/upstream-main-pr-${num}" \
            -f per_page=10 > "$closed_json"
        merged_url="$(jq -r '[.[] | select(.merged_at != null)][0].html_url // empty' "$closed_json")"
        if [ -n "$merged_url" ]; then
            merged_body="$(jq -r '[.[] | select(.merged_at != null)][0].body // ""' "$closed_json")"
            case "$merged_body" in
                *"$marker"*)
                    record skipped "#${num} already merged downstream: ${merged_url}"
                    ;;
                *)
                    record skipped "#${num} downstream PR merged at a different head; open a new upstream PR for more changes"
                    ;;
            esac
            return 0
        fi
        echo "  sync #${num}: creating downstream PR (${head_sha:0:12})"
    fi

    ensure_upstream_remote
    echo "  fetch #${num}: ${base_sha:0:12}..${head_sha:0:12}"
    if ! git fetch --no-tags --force "$UPSTREAM_REMOTE" \
        "$base_sha" "refs/pull/${num}/head:refs/remotes/${UPSTREAM_REMOTE}/pr/${num}" \
        >/dev/null; then
        record failed "#${num}: could not fetch upstream commits"
        return 1
    fi
    if ! git rev-parse --verify "${head_sha}^{commit}" >/dev/null 2>&1 ||
        ! git rev-parse --verify "${base_sha}^{commit}" >/dev/null 2>&1; then
        record failed "#${num}: fetched commits are not resolvable"
        return 1
    fi

    range="${base_sha}..${head_sha}"
    patch_title="$(one_line "$title")"
    local -a args=(
        --fork-owner "$FORK_OWNER"
        --upstream-repo "$UPSTREAM_REPO"
        --downstream-repo "$DOWNSTREAM_REPO"
        --base main
        --range "$range"
        --upstream-pr "$num"
        --pr-title "$patch_title"
    )
    if [ "$DRY_RUN" = true ]; then
        args+=(--dry-run)
    fi

    if (
        export GH_TOKEN="$PUSH_PRS_TOKEN"
        export PUSH_FORKS_TOKEN
        "$BRIDGE" "${args[@]}"
    ); then
        record synced "#${num} ${patch_title}"
    else
        record failed "#${num} ${patch_title}"
        return 1
    fi
}

write_summary() {
    local counts
    counts="synced=$(wc -l < "$TMP_DIR/synced" | tr -d ' ') skipped=$(wc -l < "$TMP_DIR/skipped" | tr -d ' ') closed=$(wc -l < "$TMP_DIR/closed" | tr -d ' ') failed=$(wc -l < "$TMP_DIR/failed" | tr -d ' ')"
    echo ""
    echo "Poll finished: ${counts}"

    [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
    {
        echo "## Upstream PR poll"
        echo ""
        echo "\`${counts}\`"
        echo ""
        for bucket in synced skipped closed failed; do
            if [ -s "$TMP_DIR/$bucket" ]; then
                echo "### ${bucket}"
                echo ""
                while IFS= read -r line; do
                    echo "- ${line}"
                done < "$TMP_DIR/$bucket"
                echo ""
            fi
        done
    } >> "$GITHUB_STEP_SUMMARY"
}

echo "Polling ${UPSTREAM_REPO} PRs targeting monorepo..."
rm -f "$TMP_DIR/prs.ndjson"
if [ -n "$ONLY_PR" ]; then
    read_api -X GET "repos/${UPSTREAM_REPO}/pulls/${ONLY_PR}" \
        | jq -c 'select(.state == "open") | {
            number, head_sha: .head.sha, base_sha: .base.sha,
            title, draft, updated_at
        }' > "$TMP_DIR/prs.ndjson"
else
    read_api -X GET "repos/${UPSTREAM_REPO}/pulls" \
        -f state=open -f base=monorepo -f sort=updated -f direction=desc \
        -f per_page=100 \
        | jq -c '.[] | {
            number, head_sha: .head.sha, base_sha: .base.sha,
            title, draft, updated_at
        }' > "$TMP_DIR/prs.ndjson"
fi

if [ ! -s "$TMP_DIR/prs.ndjson" ]; then
    echo "No open upstream PRs found."
fi

if [ -z "$ONLY_PR" ]; then
    reconcile_closed_upstream_prs
fi

processed=0
while IFS= read -r row; do
    [ -n "$row" ] || continue
    [ "$processed" -lt "$MAX_PRS" ] || {
        echo "Reached --max-prs ${MAX_PRS}; remaining PRs will be handled next poll."
        break
    }

    num="$(printf '%s' "$row" | jq -r '.number')"
    head_sha="$(printf '%s' "$row" | jq -r '.head_sha')"
    base_sha="$(printf '%s' "$row" | jq -r '.base_sha')"
    title="$(printf '%s' "$row" | jq -r '.title')"
    processed=$((processed + 1))

    if ! process_pr "$num" "$head_sha" "$base_sha" "$title"; then
        echo "  PR #${num} failed; continuing with the next one" >&2
    fi
done < "$TMP_DIR/prs.ndjson"

write_summary

if [ -s "$TMP_DIR/failed" ]; then
    exit 1
fi
