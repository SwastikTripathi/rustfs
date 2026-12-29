#!/usr/bin/env bash
#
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
#

# Sourced by the diagnostic tools and copied alongside the generated plans.
curl_admin() {
  local method="$1" url="$2"
  shift 2
  local key="${ACCESS_KEY:-${AWS_ACCESS_KEY_ID:-}}" secret="${SECRET_KEY:-${AWS_SECRET_ACCESS_KEY:-}}"
  if [[ -z "$key" || -z "$secret" || -n "${ADMIN_TOKEN:-}" ]]; then
    echo "ERROR: Admin V5 requires SigV4. Set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY." >&2
    return 1
  fi
  local args=(--fail --silent --show-error --aws-sigv4 "${AWS_SIGV4_SCOPE:-aws:amz:us-east-1:s3}" --user "$key:$secret")
  if [[ -n "${AWS_SESSION_TOKEN:-}" ]]; then
    args+=(-H "x-amz-security-token: $AWS_SESSION_TOKEN")
  fi
  curl "${args[@]}" -X "$method" "$url" "$@"
}

# Persist the intent before the first POST. A lost reply may only be recovered
# under that same request ID. Once the receipt is known, resume by job ID.
transition_job() {
  local receipt="$1" prefix="$2" objects="$3" seconds="$4"
  local intent="$receipt.request" url="${ENDPOINT%/}/rustfs/admin/v5/transitionJobs"
  local body id tmp result deployment caller
  deployment="$(curl_admin GET "${ENDPOINT%/}/rustfs/admin/v5/cluster" | jq -er '.deploymentId')" || return 1
  [[ "$deployment" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || return 1
  caller="$(python3 -c 'import hashlib, os
print(hashlib.sha256(os.environb[b"AWS_ACCESS_KEY_ID"] + b"\0" + os.environb.get(b"AWS_SESSION_TOKEN", b"")).hexdigest())')" || return 1
  if (( seconds > 3600 )); then
    echo "Admin V5 limits each job to 3600 seconds within the observation window." >&2
    seconds=3600
  fi
  body="$(jq -cn --arg bucket "$JOB_BUCKET" --arg prefix "$prefix" --arg tier "$TIER" \
    --argjson count "$objects" --argjson duration "$seconds" \
    '{bucket:$bucket,prefix:$prefix,mode:"ASYNC",maxObjects:$count,maxDurationSeconds:$duration,dryRun:false}
     + (if $tier == "" then {} else {tier:$tier} end)')" || return 1
  if [[ -f "$intent" && ! -f "$receipt" ]]; then
    # The account response does not expose a delegated credential's parent.
    # Its claim identity cannot be verified after a lost reply.
    if ! curl_admin GET "${ENDPOINT%/}/rustfs/admin/v5/account" |
        jq -e '.identityType == "ROOT" or .identityType == "IAM"' >/dev/null; then
      echo "ERROR: reconcile the original job before resuming with a delegated or unknown identity" >&2
      return 1
    fi
  fi
  if [[ ! -f "$intent" ]]; then
    if [[ -e "$receipt" ]]; then
      echo "ERROR: reconcile the existing receipt before starting a new plan" >&2
      return 1
    fi
    id="$(python3 -c 'import uuid; print(uuid.uuid4())')" || return 1
    tmp="$(mktemp "$intent.XXXXXXXX")" || return 1
    if ! jq -cn --arg id "$id" --arg url "$url" --argjson body "$body" \
        --arg deployment "$deployment" --arg caller "$caller" \
        '{requestId:$id,url:$url,body:$body,deployment:$deployment,caller:$caller}' >"$tmp" || ! ln "$tmp" "$intent" 2>/dev/null; then
      rm -f "$tmp"
      return 1
    fi
    rm -f "$tmp"
  fi
  if ! id="$(jq -er --arg url "$url" --argjson body "$body" \
       --arg deployment "$deployment" --arg caller "$caller" \
       'select(.url == $url and .body == $body and .deployment == $deployment and .caller == $caller) | .requestId' "$intent")" ||
      [[ ! "$id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]]; then
    echo "ERROR: reconcile the original transition request, deployment and caller before proceeding." >&2
    return 1
  fi
  if [[ ! -f "$receipt" ]]; then
    result="$(curl_admin POST "$url?requestId=$id" -H 'Content-Type: application/json' --data-binary "$body")" || return 1
    transition_job_id <<<"$result" >/dev/null || return 1
    tmp="$(mktemp "$receipt.XXXXXXXX")" || return 1
    if ! printf '%s\n' "$result" >"$tmp" || ! mv "$tmp" "$receipt"; then
      rm -f "$tmp"
      return 1
    fi
  fi
  transition_job_id <"$receipt"
}

transition_job_id() {
  jq -er '.name | capture("^transitionJobs/(?<job>[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})$").job'
}

audit_transition_job() {
  local job="$1" output="$2"
  if [[ -z "${MC_ALIAS:-}" ]]; then
    echo "Journal audit skipped. Set MC_ALIAS to the S3 alias to collect it." >&2
    return 0
  fi
  ./scripts/manual_transition_journal_audit.sh --endpoint "$ENDPOINT" --job-id "$job" \
    --mc-alias "$MC_ALIAS" --out-dir "$output"
}
