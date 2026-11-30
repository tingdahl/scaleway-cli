#!/usr/bin/env bash
set -euo pipefail

UPSTREAM_REPO="${UPSTREAM_REPO:-scaleway/scaleway-cli}"
FORK_REPO="${FORK_REPO:-tingdahl/scaleway-cli}"
FORK_BRANCH="${FORK_BRANCH:-main}"
SNAPCRAFT_PATH="${SNAPCRAFT_PATH:-snapcraft.yaml}"
WORKFLOW_FILE="${WORKFLOW_FILE:-sync_upstream_release.yml}"
STRIP_V="${STRIP_V:-true}"
TAG_REGEX="${TAG_REGEX:-^v[0-9]+\.[0-9]+\.[0-9]+$}"
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/snap-release-watcher/${FORK_REPO//\//_}}"
DEFAULT_TOKEN_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/snap-release-watcher/token"
GITHUB_TOKEN_FILE="${GITHUB_TOKEN_FILE:-$DEFAULT_TOKEN_FILE}"

DRY_RUN=false
VERBOSE=false

usage() {
    cat <<'EOF'
Usage: watch_upstream_release.sh [--dry-run] [-v|--verbose] [-h|--help]

Lightweight cron watcher that checks an upstream GitHub repository's latest
release using ETag caching (If-None-Match) and triggers a fork's sync workflow
via GitHub workflow_dispatch only when a new release needs syncing.

Options:
  --dry-run       Run checks and report what would be dispatched without
                  calling workflow_dispatch or modifying state files.
  -v, --verbose   Log no-op checks (304 Not Modified, up to date, etc.).
  -h, --help      Show this help message and exit.

Environment variables (defaults target tingdahl/scaleway-cli):
  UPSTREAM_REPO     Upstream GitHub repo (default: scaleway/scaleway-cli)
  FORK_REPO         Fork GitHub repo (default: tingdahl/scaleway-cli)
  FORK_BRANCH       Fork target branch (default: main)
  SNAPCRAFT_PATH    Path to snapcraft.yaml in fork (default: snapcraft.yaml)
  WORKFLOW_FILE     Workflow filename to dispatch (default: sync_upstream_release.yml)
  STRIP_V           Strip leading 'v' when comparing version (default: true)
  TAG_REGEX         Regex that upstream tag must match (default: ^v[0-9]+\.[0-9]+\.[0-9]+$)
  STATE_DIR         Directory for ETag and last-dispatched tag state
  GITHUB_TOKEN      Fine-grained PAT with Actions: Read and write on FORK_REPO
  GITHUB_TOKEN_FILE Path to file containing GITHUB_TOKEN
                    (default: ${XDG_CONFIG_HOME:-$HOME/.config}/snap-release-watcher/token)
EOF
}

while (( $# > 0 )); do
    case "$1" in
        --dry-run)
            DRY_RUN=true
            ;;
        -v|--verbose)
            VERBOSE=true
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

for cmd in curl awk sed mktemp; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: required command '$cmd' not found" >&2
        exit 1
    fi
done

log_info() {
    if [[ "$VERBOSE" == "true" ]]; then
        printf '[%s] [%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$FORK_REPO" "$*"
    fi
}

log_always() {
    printf '[%s] [%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$FORK_REPO" "$*"
}

if [[ -z "${GITHUB_TOKEN:-}" && -r "${GITHUB_TOKEN_FILE}" ]]; then
    GITHUB_TOKEN="$(tr -d '[:space:]' < "${GITHUB_TOKEN_FILE}")"
fi

tmpdir="$(mktemp -d)"
trap 'rm -rf "${tmpdir}"' EXIT

headers_file="${tmpdir}/headers"
body_file="${tmpdir}/body.json"
snapcraft_file="${tmpdir}/snapcraft.yaml"
dispatch_body="${tmpdir}/dispatch.out"

cached_etag=""
if [[ -r "${STATE_DIR}/etag" ]]; then
    cached_etag="$(tr -d '\r\n' < "${STATE_DIR}/etag")"
fi

curl_args=(
    -sS
    --connect-timeout 10
    --max-time 25
    -H "Accept: application/vnd.github+json"
    -H "User-Agent: snap-release-watcher/1.0"
    -D "${headers_file}"
    -o "${body_file}"
    -w "%{http_code}"
)

if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    curl_args+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
fi

if [[ -n "${cached_etag}" ]]; then
    curl_args+=(-H "If-None-Match: ${cached_etag}")
fi

http_code="$(curl "${curl_args[@]}" "https://api.github.com/repos/${UPSTREAM_REPO}/releases/latest")"

if [[ "${http_code}" == "304" ]]; then
    log_info "Upstream ${UPSTREAM_REPO} unchanged (HTTP 304 Not Modified)."
    exit 0
fi

if [[ "${http_code}" != "200" ]]; then
    echo "Error: GitHub API returned HTTP ${http_code} for ${UPSTREAM_REPO}/releases/latest" >&2
    head -c 500 "${body_file}" >&2 || true
    echo >&2
    exit 1
fi

extract_tag() {
    if command -v jq >/dev/null 2>&1; then
        jq -r '.tag_name // empty' "$1"
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag_name",""))' < "$1"
    else
        sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$1" | head -n1
    fi
}

tag="$(extract_tag "${body_file}")"
if [[ -z "${tag}" || ! "${tag}" =~ ${TAG_REGEX} ]]; then
    echo "Error: invalid or missing upstream tag '${tag}' (expected regex: ${TAG_REGEX})" >&2
    exit 1
fi

new_etag="$(tr -d '\r' < "${headers_file}" | awk 'tolower($1) == "etag:" { sub(/^[^:]+:[[:space:]]*/, ""); print; exit }')"

raw_url="https://raw.githubusercontent.com/${FORK_REPO}/${FORK_BRANCH}/${SNAPCRAFT_PATH}"
if ! curl -fsSL --connect-timeout 10 --max-time 25 -o "${snapcraft_file}" "${raw_url}"; then
    echo "Error: failed to fetch ${raw_url}" >&2
    exit 1
fi

current_version="$(awk '/^version:[[:space:]]*/ { gsub(/["'\'']/, "", $2); print $2; exit }' "${snapcraft_file}")"
if [[ -z "${current_version}" ]]; then
    echo "Error: failed to parse version from ${raw_url}" >&2
    exit 1
fi

if [[ "${STRIP_V}" == "true" ]]; then
    expected_version="${tag#v}"
else
    expected_version="${tag}"
fi

save_state() {
    if [[ "${DRY_RUN}" == "true" ]]; then
        return 0
    fi
    mkdir -p "${STATE_DIR}"
    if [[ -n "${new_etag}" ]]; then
        printf '%s\n' "${new_etag}" > "${STATE_DIR}/etag"
    fi
    if (( $# >= 1 )) && [[ -n "$1" ]]; then
        printf '%s\n' "$1" > "${STATE_DIR}/last_dispatched_tag"
    fi
}

if [[ "${current_version}" == "${expected_version}" ]]; then
    save_state "${tag}"
    log_info "Already up to date: ${SNAPCRAFT_PATH} is at ${current_version} (upstream ${tag})."
    exit 0
fi

last_dispatched=""
if [[ -r "${STATE_DIR}/last_dispatched_tag" ]]; then
    last_dispatched="$(tr -d '\r\n' < "${STATE_DIR}/last_dispatched_tag")"
fi

if [[ "${last_dispatched}" == "${tag}" ]]; then
    save_state ""
    log_info "Sync workflow already dispatched for ${tag} (fork currently at ${current_version}); waiting for PR merge."
    exit 0
fi

if [[ "${DRY_RUN}" == "true" ]]; then
    log_always "[dry-run] Would dispatch ${WORKFLOW_FILE} on ${FORK_REPO}@${FORK_BRANCH} with tag=${tag} (current snapcraft version: ${current_version})"
    exit 0
fi

if [[ -z "${GITHUB_TOKEN:-}" ]]; then
    echo "Error: GITHUB_TOKEN is not set and no readable token file at '${GITHUB_TOKEN_FILE}'." >&2
    echo "Create a fine-grained GitHub PAT with 'Actions: Read and write' on ${FORK_REPO} and export GITHUB_TOKEN or save it to ${GITHUB_TOKEN_FILE}." >&2
    exit 1
fi

dispatch_payload="{\"ref\":\"${FORK_BRANCH}\",\"inputs\":{\"tag\":\"${tag}\"}}"
dispatch_code="$(curl -sS --connect-timeout 10 --max-time 25 \
    -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer ${GITHUB_TOKEN}" \
    -H "User-Agent: snap-release-watcher/1.0" \
    -H "Content-Type: application/json" \
    -o "${dispatch_body}" \
    -w "%{http_code}" \
    -d "${dispatch_payload}" \
    "https://api.github.com/repos/${FORK_REPO}/actions/workflows/${WORKFLOW_FILE}/dispatches")"

if [[ "${dispatch_code}" != "204" ]]; then
    echo "Error: workflow_dispatch failed with HTTP ${dispatch_code}" >&2
    head -c 500 "${dispatch_body}" >&2 || true
    echo >&2
    exit 1
fi

save_state "${tag}"
log_always "Dispatched ${WORKFLOW_FILE} on ${FORK_REPO}@${FORK_BRANCH} for upstream release ${tag} (fork was at ${current_version})."
