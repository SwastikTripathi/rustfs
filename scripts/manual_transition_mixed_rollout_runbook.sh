#!/usr/bin/env bash
# Copyright 2026 RustFS Team
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ENDPOINT=""
ADMIN_TOKEN=""
ACCESS_KEY=""
SECRET_KEY=""
AWS_SIGV4_SCOPE="aws:amz:us-east-1:s3"
OUT_DIR=""
PHASE_MATRIX="request-only:100:0:30,canary:90:10:120,mixed:50:50:240,full-rollout:0:100:360,rollback:100:0:30"
CONCURRENCIES="8,16,32"
OBJECT_COUNTS="5k,20k,50k"
JOB_BUCKET="manual-transition"
JOB_PREFIX="journal-mixed-rollout"
TIER=""
READ_RATIO="90"
RUN_ADMIN_CHECKS=true
DRY_RUN=false

MIXED_MATRIX_SCRIPT="${PROJECT_ROOT}/scripts/manual_transition_mixed_rollout_matrix.sh"
RUNBOOK_FILE=""
COMMAND_FILE=""

usage() {
  cat <<'USAGE'
Usage:
  scripts/manual_transition_mixed_rollout_runbook.sh --endpoint <admin-api> [options]

Required:
  --endpoint            Admin API base, e.g. https://127.0.0.1:9001

Optional:
  Set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY for Admin V5 requests.
  --access-key          Access key for SigV4-signed admin calls
  --secret-key          Secret key for SigV4-signed admin calls
  --aws-sigv4-scope     curl --aws-sigv4 scope, default aws:amz:us-east-1:s3
  --job-bucket          Job bucket for transition scope (default: manual-transition)
  --job-prefix          Prefix for generated runbook phase names (default: journal-mixed-rollout)
  --tier                Transition tier (default: empty)
  --phase-matrix        Comma-separated phase spec: name:old_pct:new_pct:duration_min
  --concurrencies       Comma-separated concurrency list
  --object-counts       Comma-separated object-count workload list
  --read-ratio          Read ratio percent used in mixed workload commands
  --out-dir             Output directory for generated runbook artifacts
  --no-admin-checks     Omit generated admin check commands in the runbook
  --dry-run             Generate artifacts only; skip executable plan file creation
  --help

Artifacts:
  - mixed-rollout runbook markdown
  - matrix/run scripts from manual_transition_mixed_rollout_matrix.sh
  - reusable command template script
USAGE
}

arg_value() {
  local flag="$1"
  local value="${2:-}"
  if [[ -z "$value" || "$value" == --* ]]; then
    echo "ERROR: missing value for $flag" >&2
    exit 1
  fi
  printf '%s' "$value"
}

require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found: $cmd" >&2
    exit 1
  fi
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --endpoint)
        ENDPOINT="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --admin-token)
        ADMIN_TOKEN="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --access-key)
        ACCESS_KEY="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --secret-key)
        SECRET_KEY="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --aws-sigv4-scope)
        AWS_SIGV4_SCOPE="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --job-bucket)
        JOB_BUCKET="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --job-prefix)
        JOB_PREFIX="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --tier)
        TIER="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --phase-matrix)
        PHASE_MATRIX="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --concurrencies)
        CONCURRENCIES="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --object-counts)
        OBJECT_COUNTS="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --read-ratio)
        READ_RATIO="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --out-dir)
        OUT_DIR="$(arg_value "$1" "${2:-}")"
        shift 2
        ;;
      --no-admin-checks)
        RUN_ADMIN_CHECKS=false
        shift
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
        echo "ERROR: unknown arg: $1" >&2
        usage
        exit 1
        ;;
    esac
  done
}

main_matrix() {
  local args=("${MIXED_MATRIX_SCRIPT}" --endpoint "$ENDPOINT")

  args+=(--phase-matrix "$PHASE_MATRIX")
  args+=(--concurrencies "$CONCURRENCIES")
  args+=(--object-counts "$OBJECT_COUNTS")
  args+=(--job-bucket "$JOB_BUCKET")
  args+=(--job-prefix "$JOB_PREFIX")
  args+=(--read-ratio "$READ_RATIO")
  [[ "$RUN_ADMIN_CHECKS" == true ]] || args+=(--no-admin-checks)
  [[ -n "$OUT_DIR" ]] && args+=(--out-dir "$OUT_DIR")
  [[ "$DRY_RUN" == true ]] && args+=(--dry-run)

  "${args[@]}"
}

command_template() {
  local matrix_csv="${OUT_DIR}/mixed_rollout_matrix.csv"
  local matrix_cmd="${OUT_DIR}/run_phase_commands.sh"
  local manifest="${OUT_DIR}/mixed_rollout_checklist.md"
  local out_cmd
  local tier_note

  RUNBOOK_FILE="${OUT_DIR}/manual_transition_mixed_rollout_runbook.md"
  COMMAND_FILE="${OUT_DIR}/run_mixed_rollout_plan.sh"

  if [[ -z "$TIER" ]]; then
    tier_note="No tier value is set; default transition scope is all tiers under scope settings."
  else
    tier_note="tier=${TIER}"
  fi

  cat >"$RUNBOOK_FILE" <<'RUNBOOK'
# Manual transition mixed-version rollout runbook

## Minimum runtime checklist

- Point __ENDPOINT__ at the management listener. Set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY before running the plan.
- Keep the output directory to resume a request or follow its job. Use a fresh directory for a distinct run.
- Each V5 job runs for at most one hour inside the observation window.
- Allow GetCluster to bind the request to its deployment. Lost replies require the original IAM or root identity and GetAccount. For delegated identities, reconcile the original job before proceeding.
- Set MC_ALIAS to the S3 alias to collect optional journal evidence.
- Set S3_ENDPOINT to the data listener before seeding objects.
- matrix input: __MATRIX_CSV__
- read ratio target: __READ_RATIO__%
- scope: bucket=__JOB_BUCKET__, prefix template starts at __JOB_PREFIX__, __TIER_NOTE__
- required tools: bash, curl, jq, awk, sed, date, rg

## Commands

Use the commands below directly:

- chmod +x __COMMAND_FILE__
- bash __COMMAND_FILE__

## Notes

- generated files:
  - __MATRIX_CSV__
  - __MATRIX_CMD__
  - __MANIFEST__
  - __RUNBOOK_FILE__
  - __COMMAND_FILE__
- generated 'run_phase_commands.sh' is a per-phase audit starter; 'run_mixed_rollout_plan.sh' is the full runnable template.
- for failure-oriented rollout phases, use scripts/manual_transition_failure_samples.sh to capture auth/network/timeout attribution evidence from the produced job ids.
- for #1508 strict validation, pre-seed non-empty lifecycle-matching objects before each phase and keep both run response and terminal status/readback evidence.
- for in-flight rollback validation, set IN_FLIGHT_ROLLBACK_HOOK to a script that replaces one new node with the old binary only after observing a running job. Check the hook marker before reconciling a failed hook.
- recommended runbook order:
  1. Review 'mixed_rollout_checklist.md'.
  2. Inspect __MATRIX_CMD__ for each phase note.
  3. Run '__COMMAND_FILE__' to trigger the rollout template execution.
RUNBOOK

  perl -0pi -e "s#__ENDPOINT__#${ENDPOINT//#/#}#g" "$RUNBOOK_FILE"
  perl -0pi -e "s#__MATRIX_CSV__#${matrix_csv//#/#}#g" "$RUNBOOK_FILE"
  perl -0pi -e "s#__READ_RATIO__#${READ_RATIO//#/#}#g" "$RUNBOOK_FILE"
  perl -0pi -e "s#__JOB_BUCKET__#${JOB_BUCKET//#/#}#g" "$RUNBOOK_FILE"
  perl -0pi -e "s#__JOB_PREFIX__#${JOB_PREFIX//#/#}#g" "$RUNBOOK_FILE"
  perl -0pi -e "s#__TIER_NOTE__#${tier_note//#/#}#g" "$RUNBOOK_FILE"
  perl -0pi -e "s#__MATRIX_CMD__#${matrix_cmd//#/#}#g" "$RUNBOOK_FILE"
  perl -0pi -e "s#__MANIFEST__#${manifest//#/#}#g" "$RUNBOOK_FILE"
  perl -0pi -e "s#__RUNBOOK_FILE__#${RUNBOOK_FILE//#/#}#g" "$RUNBOOK_FILE"
  perl -0pi -e "s#__COMMAND_FILE__#${COMMAND_FILE//#/#}#g" "$RUNBOOK_FILE"

  cp "$SCRIPT_DIR/manual_transition_v5.sh" "$OUT_DIR/"
  cat >"$COMMAND_FILE" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

MIXED_MATRIX_CSV='__MIXED_MATRIX_CSV__'
ENDPOINT='__ENDPOINT__'
ACCESS_KEY='__ACCESS_KEY__'
SECRET_KEY='__SECRET_KEY__'
AWS_SIGV4_SCOPE='__AWS_SIGV4_SCOPE__'
JOB_BUCKET='__JOB_BUCKET__'
JOB_PREFIX='__JOB_PREFIX__'
TIER='__TIER__'
OUT_DIR='__OUT_DIR__'
POLL_SECONDS="${POLL_SECONDS:-120}"
S3_ENDPOINT="${S3_ENDPOINT:?Set S3_ENDPOINT to the separate S3 data listener}"
IN_FLIGHT_ROLLBACK_HOOK="${IN_FLIGHT_ROLLBACK_HOOK:-}"

require_cmd() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found: $cmd" >&2
    exit 1
  fi
}

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/manual_transition_v5.sh"
export AWS_SIGV4_SCOPE
export AWS_ACCESS_KEY_ID="${ACCESS_KEY:-${AWS_ACCESS_KEY_ID:?Set AWS_ACCESS_KEY_ID}}"
export AWS_SECRET_ACCESS_KEY="${SECRET_KEY:-${AWS_SECRET_ACCESS_KEY:?Set AWS_SECRET_ACCESS_KEY}}"

curl_s3() {
  curl_admin "$@"
}

is_terminal_status() {
  case "$1" in
    completed|partial|failed|cancelled|unknown)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

normalize_object_count() {
  local raw
  local lower
  raw="$1"
  raw="${raw// /}"
  lower="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"

  if [[ "$lower" =~ ^([0-9]+)$ ]]; then
    echo "$lower"
    return 0
  fi

  if [[ "$lower" =~ ^([0-9]+)k$ ]]; then
    echo $((BASH_REMATCH[1] * 1000))
    return 0
  fi

  if [[ "$lower" =~ ^([0-9]+)m$ ]]; then
    echo $((BASH_REMATCH[1] * 1000000))
    return 0
  fi

  echo ""
  return 1
}

seed_phase_workload() {
  local phase="$1"
  local prefix="$2"
  local object_count="$3"
  local result_tag="$4"
  local lifecycle_file="${OUT_DIR}/lifecycle-${result_tag}.xml"
  local object_key="${prefix}/probe-${result_tag}.txt"

  if [[ -z "$TIER" ]]; then
    echo "ERROR: --tier is required for non-empty mixed-rollout evidence seeding" >&2
    return 1
  fi

  curl_s3 PUT "${S3_ENDPOINT%/}/${JOB_BUCKET}" -o "${OUT_DIR}/create-bucket-${result_tag}.response" -w "%{http_code}\n" \
    >"${OUT_DIR}/create-bucket-${result_tag}.http_code" || true

  cat >"$lifecycle_file" <<XML
<LifecycleConfiguration>
  <Rule>
    <ID>manual-transition-${phase}</ID>
    <Filter><Prefix>${prefix}</Prefix></Filter>
    <Status>Enabled</Status>
    <Transition><Days>0</Days><StorageClass>${TIER}</StorageClass></Transition>
  </Rule>
</LifecycleConfiguration>
XML
  curl_s3 PUT "${S3_ENDPOINT%/}/${JOB_BUCKET}?lifecycle" -H 'Content-Type: application/xml' --data-binary "@${lifecycle_file}" \
    -o "${OUT_DIR}/put-lifecycle-${result_tag}.response" -w "%{http_code}\n" >"${OUT_DIR}/put-lifecycle-${result_tag}.http_code"

  curl_s3 PUT "${S3_ENDPOINT%/}/${JOB_BUCKET}/${object_key}" --data-binary "rustfs #1508 ${phase} non-empty transition probe" \
    -o "${OUT_DIR}/put-object-${result_tag}.response" -w "%{http_code}\n" >"${OUT_DIR}/put-object-${result_tag}.http_code"

  echo "$object_key" >"${OUT_DIR}/object-key-${result_tag}.txt"
  if (( object_count > 1 )); then
    echo "[info] seeded one required probe object for ${phase}; caller may pre-seed the remaining $((object_count - 1)) objects under ${prefix}"
  fi
}

head_phase_probe() {
  local result_tag="$1"
  local object_key
  object_key="$(cat "${OUT_DIR}/object-key-${result_tag}.txt")"
  curl_s3 HEAD "${S3_ENDPOINT%/}/${JOB_BUCKET}/${object_key}" -D "${OUT_DIR}/head-object-${result_tag}.headers" \
    -o /dev/null -w "%{http_code}\n" >"${OUT_DIR}/head-object-${result_tag}.http_code" || true
}

run_transition() {
  local phase="$1"
  local concurrency="$2"
  local object_count_label="$3"
  local duration_min="$4"
  local duration_sec
  local object_count
  local prefix
  local job_id
  local status_url
  local status_json
  local result_tag
  local status

  duration_sec=$((duration_min * 60))
  if ! object_count="$(normalize_object_count "$object_count_label")"; then
    echo "[warn] skip ${phase}: invalid object_count=${object_count_label}" >&2
    return 0
  fi
  if (( object_count > 100000 || duration_sec <= 0 )); then
    echo "ERROR: the V5 job requires 1..100000 objects and a positive duration" >&2
    return 1
  fi
  if (( object_count <= 0 )); then
    echo "[warn] skip ${phase}: non-positive object_count=${object_count}" >&2
    return 0
  fi

  prefix="${JOB_PREFIX}/${phase}/${concurrency}c_${object_count_label}o"
  result_tag="${phase}-${concurrency}-${object_count_label}"
  local receipt="${OUT_DIR}/run-response-${result_tag}.json"
  if [[ ! -e "$receipt.request" && ! -e "$receipt" ]]; then
    seed_phase_workload "$phase" "$prefix" "$object_count" "$result_tag"
  fi
  echo "==> phase=${phase} concurrency=${concurrency} object_count=${object_count} duration_min=${duration_min}"
  job_id="$(transition_job "$receipt" "$prefix" "$object_count" "$duration_sec")" || return 1
  echo "job_id=${job_id}"
  status_url="${ENDPOINT%/}/rustfs/admin/v5/transitionJobs/${job_id}?view=DETAIL"
  echo "status_url=${status_url}"
  for _ in $(seq 1 "$POLL_SECONDS"); do
    status_json="$(curl_admin GET "$status_url")"
    printf '%s\n' "$status_json" > "${OUT_DIR}/status-${result_tag}.json"
    status="$(printf '%s' "$status_json" | jq -r '.status // ""')"
    if is_terminal_status "$status"; then
      break
    fi
    if [[ "$status" == running && -n "$IN_FLIGHT_ROLLBACK_HOOK" && ! -e "$receipt.hook" ]]; then
      # A hook can replace a node. Never repeat an uncertain invocation.
      (set -C; printf '%s\n' "$job_id" >"$receipt.hook") || return 1
      "$IN_FLIGHT_ROLLBACK_HOOK" "$phase" "$job_id" "$status_url" "$OUT_DIR" || return 1
    fi
    sleep 1
  done
  audit_transition_job "$job_id" "${OUT_DIR}/journal-audit-${result_tag}" || return 1
  head_phase_probe "$result_tag"
  printf '%s\n' "$status_json" | jq '{job_id, status, bucket, prefix, tier, report, queue_snapshot, failure_reason}'
}

main() {
  require_cmd bash
  require_cmd curl
  require_cmd python3
  require_cmd jq
  require_cmd awk
  require_cmd sed
  if [[ ! -f "$MIXED_MATRIX_CSV" ]]; then
    echo "ERROR: expected matrix file missing: $MIXED_MATRIX_CSV" >&2
    echo "Run manual_transition_mixed_rollout_matrix.sh first." >&2
    exit 1
  fi

  while IFS=',' read -r phase old_pct new_pct duration_min concurrency object_count read_ratio gate admin_check; do
    if [[ -z "$phase" || "$phase" == "phase" ]]; then
      continue
    fi
    run_transition "$phase" "$concurrency" "$object_count" "$duration_min"
    echo ""
  done < <(tail -n +2 "$MIXED_MATRIX_CSV")
}

main "$@"
EOF

  perl -0pi -e "s#__MIXED_MATRIX_CSV__#${matrix_csv//#/#}#g" "$COMMAND_FILE"
  perl -0pi -e "s#__ENDPOINT__#${ENDPOINT//#/#}#g" "$COMMAND_FILE"
  perl -0pi -e "s#__ACCESS_KEY__#${ACCESS_KEY//#/#}#g" "$COMMAND_FILE"
  perl -0pi -e "s#__SECRET_KEY__#${SECRET_KEY//#/#}#g" "$COMMAND_FILE"
  perl -0pi -e "s#__AWS_SIGV4_SCOPE__#${AWS_SIGV4_SCOPE//#/#}#g" "$COMMAND_FILE"
  perl -0pi -e "s#__JOB_BUCKET__#${JOB_BUCKET//#/#}#g" "$COMMAND_FILE"
  perl -0pi -e "s#__JOB_PREFIX__#${JOB_PREFIX//#/#}#g" "$COMMAND_FILE"
  perl -0pi -e "s#__TIER__#${TIER//#/#}#g" "$COMMAND_FILE"
  perl -0pi -e "s#__OUT_DIR__#${OUT_DIR//#/#}#g" "$COMMAND_FILE"
  chmod +x "$COMMAND_FILE"
}

main() {
  parse_args "$@"
  if [[ -z "$ENDPOINT" ]]; then
    echo "ERROR: --endpoint is required" >&2
    usage
    exit 1
  fi

  if [[ -z "$OUT_DIR" ]]; then
    OUT_DIR="${PROJECT_ROOT}/target/manual-transition-mixed-rollout-runbook/$(date +%Y%m%dT%H%M%S)"
  fi

  mkdir -p "$OUT_DIR"
  require_cmd awk
  require_cmd jq
  if [[ -n "$ADMIN_TOKEN" && ( -n "$ACCESS_KEY" || -n "$SECRET_KEY" ) ]]; then
    echo "ERROR: --admin-token cannot be combined with --access-key/--secret-key" >&2
    exit 1
  fi
  if [[ -n "$ADMIN_TOKEN" ]]; then
    echo "ERROR: Admin V5 requires SigV4 credentials" >&2
    exit 1
  fi
  if [[ -n "$ACCESS_KEY" && -z "$SECRET_KEY" || -z "$ACCESS_KEY" && -n "$SECRET_KEY" ]]; then
    echo "ERROR: --access-key and --secret-key must be provided together" >&2
    exit 1
  fi

  main_matrix
  command_template

  echo "Generated runbook: ${RUNBOOK_FILE}"
}

main "$@"
