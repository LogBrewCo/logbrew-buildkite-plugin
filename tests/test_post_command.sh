#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
hook="${repo_root}/hooks/post-command"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/logbrew-buildkite-test.XXXXXX")"
server_pid=""

cleanup() {
  if [[ -n "$server_pid" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

capture_file="${tmp_dir}/requests.jsonl"
port_file="${tmp_dir}/port"
status_file="${tmp_dir}/status"
printf '200\n' >"$status_file"
: >"$capture_file"

python3 - "$capture_file" "$port_file" "$status_file" <<'PY' &
import http.server
import json
import sys

capture_path, port_path, status_path = sys.argv[1], sys.argv[2], sys.argv[3]

class IntakeHandler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length).decode("utf-8", errors="replace")
        try:
            code = int(open(status_path, encoding="utf-8").read().strip())
        except Exception:
            code = 200
        record = {
            "method": "POST",
            "path": self.path,
            "authorization": self.headers.get("Authorization", ""),
            "content_type": self.headers.get("Content-Type", ""),
            "body": body,
        }
        with open(capture_path, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(record) + "\n")
        response = json.dumps({"ok": 200 <= code < 300}).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)

    def log_message(self, format, *args):
        return

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), IntakeHandler)
with open(port_path, "w", encoding="utf-8") as fh:
    fh.write(str(server.server_address[1]) + "\n")
server.serve_forever()
PY
server_pid="$!"

for _ in $(seq 1 50); do
  if [[ -s "$port_file" ]]; then
    break
  fi
  sleep 0.05
done
[[ -s "$port_file" ]] || {
  printf 'FAIL: loopback intake server did not start\n' >&2
  exit 1
}

port="$(cat "$port_file")"
api_url="http://127.0.0.1:${port}"
ingest_key="lbw_ingest_example_key_for_tests"
read_key="lbw_read_example_key_for_tests"

failures=0

fail_case() {
  printf 'FAIL %s: %s\n' "$1" "$2" >&2
  failures=$((failures + 1))
}

pass_case() {
  printf 'ok   %s\n' "$1"
}

reset_intake() {
  : >"$capture_file"
  printf '%s\n' "${1:-200}" >"$status_file"
}

run_hook() {
  local out_file="$1"
  shift
  local status=0
  env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" "$@" bash "$hook" >"$out_file" 2>&1 || status=$?
  printf '%s\n' "$status"
}

assert_py() {
  local name="$1"
  shift
  if python3 - "$capture_file" "$@" 2>"${tmp_dir}/py.err"; then
    pass_case "$name"
  else
    fail_case "$name" "$(cat "${tmp_dir}/py.err")"
  fi
}

# a) Success build sends valid log batch with Authorization header and Buildkite attributes
reset_intake 200
rc="$(run_hook "${tmp_dir}/out-success" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$api_url" \
  LOGBREW_SERVER_API_KEY="$ingest_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="0" \
  BUILDKITE_PIPELINE_SLUG="checkout-ci" \
  BUILDKITE_BRANCH="main" \
  BUILDKITE_COMMIT="0123456789abcdef0123456789abcdef01234567" \
  BUILDKITE_BUILD_ID="build-100" \
  BUILDKITE_JOB_ID="job-200" \
  BUILDKITE_BUILD_URL="https://buildkite.com/example/checkout-ci/builds/100" \
  BUILDKITE_LABEL="Run unit tests")"

if [[ "$rc" != "0" ]]; then
  fail_case "success build exit code" "expected 0, got $rc ($(cat "${tmp_dir}/out-success"))"
elif grep -qF "$ingest_key" "${tmp_dir}/out-success"; then
  fail_case "success build secret redaction" "API key appeared in output"
else
  assert_py "success build sends valid log batch" "$ingest_key" <<'PY'
import json, sys
records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert len(records) == 1, f"expected 1 request, got {len(records)}"
req = records[0]
assert req["path"] == "/v1/events", req["path"]
assert req["authorization"] == f"Bearer {sys.argv[2]}", req["authorization"]
assert req["content_type"] == "application/json", req["content_type"]
payload = json.loads(req["body"])
assert payload["sdk"] == {"name": "logbrew-buildkite-plugin", "language": "bash", "version": "1.0.1"}
assert len(payload["events"]) == 1
ev = payload["events"][0]
assert ev["type"] == "log"
assert ev["id"] == "bk-job-200-log"
assert ev["timestamp"].endswith("Z")
attrs = ev["attributes"]
assert attrs["level"] == "info"
assert attrs["context"]["schemaVersion"] == 1
assert attrs["context"]["resource"]["service"]["name"] == "checkout-api"
assert attrs["context"]["resource"]["deployment"] == {
    "environment": "ci",
    "release": "0123456789abcdef0123456789abcdef01234567",
}
assert attrs["buildkite.pipeline"] == "checkout-ci"
assert attrs["buildkite.branch"] == "main"
assert attrs["buildkite.commit"] == "0123456789abcdef0123456789abcdef01234567"
assert attrs["buildkite.build_id"] == "build-100"
assert attrs["buildkite.job_id"] == "job-200"
assert attrs["buildkite.build_url"] == "https://buildkite.com/example/checkout-ci/builds/100"
assert attrs["buildkite.exit_status"] == 0
PY
fi

# b) Failed build sends both log and issue events with error metadata and buildkite.build_url
reset_intake 200
rc="$(run_hook "${tmp_dir}/out-fail" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_ENVIRONMENT="staging" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="${api_url}/" \
  LOGBREW_SERVER_API_KEY="$ingest_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="1" \
  BUILDKITE_PIPELINE_SLUG="checkout-ci" \
  BUILDKITE_BRANCH="release/2026" \
  BUILDKITE_COMMIT="abcdef0123456789" \
  BUILDKITE_BUILD_ID="build-101" \
  BUILDKITE_JOB_ID="job-201" \
  BUILDKITE_BUILD_URL="https://buildkite.com/example/checkout-ci/builds/101" \
  BUILDKITE_LABEL="Integration suite")"

if [[ "$rc" != "0" ]]; then
  fail_case "failed build hook exit" "expected 0, got $rc ($(cat "${tmp_dir}/out-fail"))"
else
  assert_py "failed build sends log and issue events" <<'PY'
import json, sys
records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert len(records) == 1
req = records[0]
assert req["path"] == "/v1/events", req["path"]
payload = json.loads(req["body"])
assert len(payload["events"]) == 2
log_ev, issue_ev = payload["events"]
assert log_ev["type"] == "log"
assert issue_ev["type"] == "issue"
assert log_ev["id"] != issue_ev["id"]
assert log_ev["attributes"]["level"] == "error"
assert log_ev["attributes"]["buildkite.exit_status"] == 1
assert log_ev["attributes"]["context"]["resource"]["deployment"]["environment"] == "staging"
attrs = issue_ev["attributes"]
assert attrs["level"] == "error"
assert "Integration suite" in attrs["title"]
assert attrs["exception"]["type"] == "BuildkiteCommandError"
assert attrs["buildkite.build_url"] == "https://buildkite.com/example/checkout-ci/builds/101"
assert attrs["buildkite.exit_status"] == 1
assert attrs["metadata"]["errorName"] == "BuildkiteCommandError"
assert attrs["metadata"]["exitStatus"] == 1
assert attrs["metadata"]["buildkite.build_url"] == "https://buildkite.com/example/checkout-ci/builds/101"
assert attrs["metadata"]["issueGroupingKey"] == "buildkite:checkout-ci:Integration suite"
PY
fi

# c) capture-on: failure skips exit 0 and sends on exit 1
reset_intake 200
rc_skip="$(run_hook "${tmp_dir}/out-cap-skip" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$api_url" \
  BUILDKITE_PLUGIN_LOGBREW_CAPTURE_ON="failure" \
  LOGBREW_SERVER_API_KEY="$ingest_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="0" \
  BUILDKITE_JOB_ID="job-skip")"

if [[ "$rc_skip" != "0" ]] || [[ -s "$capture_file" ]]; then
  fail_case "capture-on failure skips exit 0" "rc=$rc_skip requests=$(wc -l <"$capture_file")"
else
  pass_case "capture-on failure skips exit 0"
fi

reset_intake 200
rc_send="$(run_hook "${tmp_dir}/out-cap-send" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$api_url" \
  BUILDKITE_PLUGIN_LOGBREW_CAPTURE_ON="failure" \
  LOGBREW_SERVER_API_KEY="$ingest_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="1" \
  BUILDKITE_JOB_ID="job-send")"

if [[ "$rc_send" != "0" ]]; then
  fail_case "capture-on failure sends on exit 1" "expected 0, got $rc_send"
else
  assert_py "capture-on failure sends on exit 1" <<'PY'
import json, sys
records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert len(records) == 1
events = json.loads(records[0]["body"])["events"]
assert [e["type"] for e in events] == ["log", "issue"]
PY
fi

# d) Missing API key, lbw_read_ rejection, and HTTP 500 respect fail-on-error
reset_intake 200
rc_missing_soft="$(run_hook "${tmp_dir}/out-missing-soft" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$api_url" \
  BUILDKITE_PLUGIN_LOGBREW_FAIL_ON_ERROR="false" \
  BUILDKITE_COMMAND_EXIT_STATUS="0")"
rc_missing_hard="$(run_hook "${tmp_dir}/out-missing-hard" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$api_url" \
  BUILDKITE_PLUGIN_LOGBREW_FAIL_ON_ERROR="true" \
  BUILDKITE_COMMAND_EXIT_STATUS="0")"

if [[ "$rc_missing_soft" == "0" && "$rc_missing_hard" == "1" ]] && [[ ! -s "$capture_file" ]]; then
  pass_case "missing API key honors fail-on-error"
else
  fail_case "missing API key honors fail-on-error" "soft=$rc_missing_soft hard=$rc_missing_hard"
fi

reset_intake 200
rc_read_soft="$(run_hook "${tmp_dir}/out-read-soft" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$api_url" \
  BUILDKITE_PLUGIN_LOGBREW_API_KEY_ENV="CUSTOM_KEY" \
  CUSTOM_KEY="$read_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="0")"
rc_read_hard="$(run_hook "${tmp_dir}/out-read-hard" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$api_url" \
  BUILDKITE_PLUGIN_LOGBREW_API_KEY_ENV="CUSTOM_KEY" \
  BUILDKITE_PLUGIN_LOGBREW_FAIL_ON_ERROR="true" \
  CUSTOM_KEY="$read_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="0")"

if [[ "$rc_read_soft" == "0" && "$rc_read_hard" == "1" ]] &&
  [[ ! -s "$capture_file" ]] &&
  grep -qF "lbw_read_" "${tmp_dir}/out-read-hard" &&
  ! grep -qF "$read_key" "${tmp_dir}/out-read-soft" &&
  ! grep -qF "$read_key" "${tmp_dir}/out-read-hard"; then
  pass_case "read-only key rejected without leaking secret"
else
  fail_case "read-only key rejected without leaking secret" "soft=$rc_read_soft hard=$rc_read_hard"
fi

reset_intake 500
rc_500_soft="$(run_hook "${tmp_dir}/out-500-soft" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$api_url" \
  BUILDKITE_PLUGIN_LOGBREW_FAIL_ON_ERROR="false" \
  LOGBREW_SERVER_API_KEY="$ingest_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="0")"
rc_500_hard="$(run_hook "${tmp_dir}/out-500-hard" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$api_url" \
  BUILDKITE_PLUGIN_LOGBREW_FAIL_ON_ERROR="true" \
  LOGBREW_SERVER_API_KEY="$ingest_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="0")"

if [[ "$rc_500_soft" == "0" && "$rc_500_hard" == "1" ]] &&
  ! grep -qF "$ingest_key" "${tmp_dir}/out-500-soft" &&
  ! grep -qF "$ingest_key" "${tmp_dir}/out-500-hard"; then
  pass_case "HTTP 500 honors fail-on-error and redacts secret"
else
  fail_case "HTTP 500 honors fail-on-error and redacts secret" "soft=$rc_500_soft hard=$rc_500_hard"
fi

# e) Secret redaction on connection failure and api-url control-character rejection
reset_intake 200
bad_api_url=$'http://127.0.0.1:8080/\x1fbad'
rc_bad_url="$(run_hook "${tmp_dir}/out-bad-url" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$bad_api_url" \
  BUILDKITE_PLUGIN_LOGBREW_FAIL_ON_ERROR="true" \
  LOGBREW_SERVER_API_KEY="$ingest_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="0")"

if [[ "$rc_bad_url" == "1" ]] && [[ ! -s "$capture_file" ]] && ! grep -qF "$ingest_key" "${tmp_dir}/out-bad-url"; then
  pass_case "api-url control character rejected"
else
  fail_case "api-url control character rejected" "rc=$rc_bad_url"
fi

rc_conn_err="$(run_hook "${tmp_dir}/out-conn-err" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="http://127.0.0.1:1" \
  BUILDKITE_PLUGIN_LOGBREW_FAIL_ON_ERROR="true" \
  LOGBREW_SERVER_API_KEY="$ingest_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="0")"

if [[ "$rc_conn_err" == "1" ]] && ! grep -qF "$ingest_key" "${tmp_dir}/out-conn-err"; then
  pass_case "connection error redacts secret"
else
  fail_case "connection error redacts secret" "rc=$rc_conn_err"
fi

# f) JSON escaping safety (jq path and pure-bash fallback without jq)
tricky_branch=$'feature/"quoted"\\slash\nline2\ttab'
tricky_label=$'Deploy "prod" \\ path\nwith\tcontrol\x1b[31m'

reset_intake 200
rc_jq_esc="$(run_hook "${tmp_dir}/out-jq-esc" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$api_url" \
  LOGBREW_SERVER_API_KEY="$ingest_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="1" \
  BUILDKITE_PIPELINE_SLUG="deploy-pipe" \
  BUILDKITE_BRANCH="$tricky_branch" \
  BUILDKITE_LABEL="$tricky_label" \
  BUILDKITE_JOB_ID="job-esc-jq")"

if [[ "$rc_jq_esc" != "0" ]]; then
  fail_case "JSON escaping (jq)" "expected 0, got $rc_jq_esc"
else
  assert_py "JSON escaping (jq)" "$tricky_branch" "$tricky_label" <<'PY'
import json, sys
records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert len(records) == 1
payload = json.loads(records[0]["body"])
assert len(payload["events"]) == 2
for ev in payload["events"]:
    assert ev["attributes"]["buildkite.branch"] == sys.argv[2]
    assert ev["attributes"]["buildkite.label"] == sys.argv[3]
PY
fi

min_bin="${tmp_dir}/min-bin"
mkdir -p "$min_bin"
for cmd in bash curl date mktemp rm; do
  ln -s "$(command -v "$cmd")" "${min_bin}/${cmd}"
done

reset_intake 200
rc_bash_esc=0
env -i PATH="$min_bin" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" \
  BUILDKITE_PLUGIN_LOGBREW_SERVICE="checkout-api" \
  BUILDKITE_PLUGIN_LOGBREW_API_URL="$api_url" \
  LOGBREW_SERVER_API_KEY="$ingest_key" \
  BUILDKITE_COMMAND_EXIT_STATUS="1" \
  BUILDKITE_PIPELINE_SLUG="deploy-pipe" \
  BUILDKITE_BRANCH="$tricky_branch" \
  BUILDKITE_LABEL="$tricky_label" \
  BUILDKITE_JOB_ID="job-esc-bash" \
  bash "$hook" >"${tmp_dir}/out-bash-esc" 2>&1 || rc_bash_esc=$?

if [[ "$rc_bash_esc" != "0" ]]; then
  fail_case "JSON escaping (pure-bash fallback)" "expected 0, got $rc_bash_esc ($(cat "${tmp_dir}/out-bash-esc"))"
else
  assert_py "JSON escaping (pure-bash fallback)" "$tricky_branch" "$tricky_label" <<'PY'
import json, sys
records = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
assert len(records) == 1
payload = json.loads(records[0]["body"])
assert len(payload["events"]) == 2
for ev in payload["events"]:
    assert ev["attributes"]["buildkite.branch"] == sys.argv[2]
    assert ev["attributes"]["buildkite.label"] == sys.argv[3]
PY
fi

if ((failures > 0)); then
  printf '%d test(s) failed\n' "$failures" >&2
  exit 1
fi
printf 'all post-command tests passed\n'
