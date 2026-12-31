#!/usr/bin/env bash
# Copyright (c) 2026 Hygon Information Technology Co., Ltd.
# SPDX-License-Identifier: BSD-3-Clause
#
# Dispatch a workflow_dispatch workflow in another repository, discover the
# newly created run, and wait for it to finish. `gh workflow run` does not
# reliably print the run URL, so match the new run in `gh run list`.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: run-external-workflow.sh --repo OWNER/REPO --workflow FILE --match-title REGEX [options]

Required:
  --repo OWNER/REPO          Repository containing the workflow
  --workflow FILE            Workflow file name, e.g. external-model-test.yml
  --match-title REGEX        Match the new run's displayTitle (ERE); make it unique per invocation

Options:
  --ref REF                  Git ref to dispatch (default: main)
  --field KEY=VALUE          Workflow input; may be repeated
  --poll-interval SECONDS    Poll interval after the run is found (default: 30)
  --timeout-seconds SECONDS  Overall dispatch + wait timeout (default: 21600)
  --summary-label LABEL      Append a Markdown link to GITHUB_STEP_SUMMARY
  -h, --help                 Show this help

Prints the run URL on success. Diagnostics go to stderr. When GITHUB_OUTPUT is
set, writes run_id and run_url outputs for the calling job.
EOF
}

REPO=""
WORKFLOW=""
REF="main"
MATCH_TITLE=""
SUMMARY_LABEL=""
POLL_INTERVAL=30
TIMEOUT_SECONDS=21600
FIELDS=()

while (($# > 0)); do
  case "$1" in
    --repo) REPO="${2:?}"; shift 2 ;;
    --workflow) WORKFLOW="${2:?}"; shift 2 ;;
    --ref) REF="${2:?}"; shift 2 ;;
    --field) FIELDS+=("${2:?}"); shift 2 ;;
    --match-title) MATCH_TITLE="${2:?}"; shift 2 ;;
    --summary-label) SUMMARY_LABEL="${2:?}"; shift 2 ;;
    --poll-interval) POLL_INTERVAL="${2:?}"; shift 2 ;;
    --timeout-seconds) TIMEOUT_SECONDS="${2:?}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

: "${REPO:?}"; : "${WORKFLOW:?}"; : "${REF:?}"; : "${MATCH_TITLE:?}"
[[ "${POLL_INTERVAL}" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid --poll-interval" >&2; exit 2; }
[[ "${TIMEOUT_SECONDS}" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid --timeout-seconds" >&2; exit 2; }
command -v gh >/dev/null 2>&1 || { echo "gh CLI is required" >&2; exit 127; }

before_id="$(gh run list -R "${REPO}" --workflow "${WORKFLOW}" --event workflow_dispatch \
  --limit 1 --json databaseId --jq '.[0].databaseId // 0')"
before_id="${before_id:-0}"

dispatch_args=(workflow run "${WORKFLOW}" -R "${REPO}" --ref "${REF}")
for field in "${FIELDS[@]}"; do
  dispatch_args+=(-f "${field}")
done
gh "${dispatch_args[@]}" >/dev/null

deadline=$((SECONDS + TIMEOUT_SECONDS))
run_id=""
run_url=""
while ((SECONDS < deadline)); do
  candidates=()
  while IFS=$'\t' read -r candidate_id title candidate_url; do
    [[ "${candidate_id}" =~ ^[0-9]+$ ]] || continue
    ((candidate_id > before_id)) || continue
    if ! [[ "${title}" =~ ${MATCH_TITLE} ]]; then continue; fi
    candidates+=("${candidate_id}"$'\t'"${candidate_url}")
  done < <(gh run list -R "${REPO}" --workflow "${WORKFLOW}" --event workflow_dispatch \
    --limit 30 --json databaseId,displayTitle,url \
    --jq '.[] | "\(.databaseId)\t\(.displayTitle)\t\(.url)"' | sort -t $'\t' -k1,1n)

  if ((${#candidates[@]} > 1)); then
    echo "::error::Found ${#candidates[@]} new runs matching --match-title after dispatch; cannot determine which run belongs to this call. Use a unique title or check manually:" >&2
    printf '  %s\n' "${candidates[@]}" >&2
    exit 1
  fi
  if ((${#candidates[@]} == 1)); then
    IFS=$'\t' read -r run_id run_url <<< "${candidates[0]}"
    break
  fi
  sleep 5
done

if [[ -z "${run_id}" || -z "${run_url}" ]]; then
  echo "::error::Could not find the dispatched ${REPO}/${WORKFLOW} run." >&2
  exit 1
fi

echo "Dispatched ${REPO}/${WORKFLOW}: ${run_url}" >&2
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  printf 'run_id=%s\nrun_url=%s\n' "${run_id}" "${run_url}" >> "${GITHUB_OUTPUT}"
fi
if [[ -n "${SUMMARY_LABEL}" && -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  printf '[%s](%s)\n' "${SUMMARY_LABEL}" "${run_url}" >> "${GITHUB_STEP_SUMMARY}"
fi

while ((SECONDS < deadline)); do
  if ! state="$(gh api "repos/${REPO}/actions/runs/${run_id}" --jq '.conclusion // .status')"; then
    echo "::warning::Failed to query ${REPO}/${WORKFLOW} run ${run_id}; retrying." >&2
    sleep "${POLL_INTERVAL}"
    continue
  fi
  case "${state}" in
    success)
      echo "${run_url}"
      exit 0
      ;;
    queued|in_progress|waiting|pending|requested)
      sleep "${POLL_INTERVAL}"
      ;;
    *)
      echo "::error::External workflow ${REPO}/${WORKFLOW} did not pass (${state}): ${run_url}" >&2
      exit 1
      ;;
  esac
done

echo "::error::Timed out waiting for ${REPO}/${WORKFLOW}: ${run_url}" >&2
exit 1
