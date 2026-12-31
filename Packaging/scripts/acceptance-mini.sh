#!/usr/bin/env bash
set -euo pipefail

BUNDLE_DIR=""
OUT_RECEIPT=""
ALLOW_ADHOC_DEV=0

usage() {
  cat <<'USAGE'
Usage: acceptance-mini.sh --bundle-dir <path> [--out-receipt <path>] [--allow-adhoc-dev]
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bundle-dir)
      [[ $# -ge 2 ]] || { echo "error: --bundle-dir requires a value" >&2; exit 2; }
      BUNDLE_DIR="$2"
      shift 2
      ;;
    --out-receipt)
      [[ $# -ge 2 ]] || { echo "error: --out-receipt requires a value" >&2; exit 2; }
      OUT_RECEIPT="$2"
      shift 2
      ;;
    --allow-adhoc-dev)
      ALLOW_ADHOC_DEV=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "${BUNDLE_DIR}" ]]; then
  echo "error: --bundle-dir is required" >&2
  usage >&2
  exit 2
fi

BUNDLE_DIR="$(cd "${BUNDLE_DIR}" && pwd)"
HOST_BIN="${BUNDLE_DIR}/JanusHost.app/Contents/MacOS/JanusHostApp"
CLI_BIN="${BUNDLE_DIR}/janus"
MCP_BIN="${BUNDLE_DIR}/janus-mcp"

for req in "${HOST_BIN}" "${CLI_BIN}" "${MCP_BIN}"; do
  if [[ ! -x "${req}" ]]; then
    echo "error: missing executable: ${req}" >&2
    exit 1
  fi
done

ACC_BASE="${HOME}/Library/Application Support/Janus"
CREATED_ACC_BASE=0
if [[ ! -d "${ACC_BASE}" ]]; then
  CREATED_ACC_BASE=1
fi
mkdir -p "${ACC_BASE}"
chmod 700 "${ACC_BASE}"
TMP_ROOT=""
HOST_PID=""
cleanup() {
  if [[ -n "${HOST_PID}" ]] && kill -0 "${HOST_PID}" >/dev/null 2>&1; then
    kill -TERM "${HOST_PID}" >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do
      if ! kill -0 "${HOST_PID}" >/dev/null 2>&1; then
        break
      fi
      sleep 0.1
    done
    if kill -0 "${HOST_PID}" >/dev/null 2>&1; then
      kill -KILL "${HOST_PID}" >/dev/null 2>&1 || true
    fi
  fi
  if [[ -n "${TMP_ROOT}" ]]; then
    rm -rf "${TMP_ROOT}"
  fi
  if [[ "${CREATED_ACC_BASE}" -eq 1 ]]; then
    rmdir "${ACC_BASE}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

TMP_ROOT="$(mktemp -d "${ACC_BASE}/acc.XXXXXX")"
chmod 700 "${TMP_ROOT}"
SOCK_PATH="${TMP_ROOT}/janus.sock"
if [[ ${#SOCK_PATH} -ge 104 ]]; then
  echo "error: socket path exceeds 103 bytes: ${#SOCK_PATH}" >&2
  exit 1
fi

ALLOWLIST_PATH="${TMP_ROOT}/allowlist.json"
AUDIT_LOG="${TMP_ROOT}/audit.log"
HOST_LOG="${TMP_ROOT}/host.stderr.log"

cat > "${ALLOWLIST_PATH}" <<'JSON'
{
  "version": 1,
  "policyVersion": "v1",
  "targets": [
    {
      "id": "test_window",
      "bundleIdentifier": "com.lixiaolai.janus.test-target",
      "allowedOperations": ["test_window.title", "ax.tree", "capture"]
    }
  ]
}
JSON
chmod 600 "${ALLOWLIST_PATH}"
: > "${AUDIT_LOG}"
chmod 600 "${AUDIT_LOG}"

HOST_ARGS=(
  --daemon-only
  --socket "${SOCK_PATH}"
  --allowlist "${ALLOWLIST_PATH}"
  --audit-log "${AUDIT_LOG}"
)
if [[ "${ALLOW_ADHOC_DEV}" -eq 1 ]]; then
  HOST_ARGS+=(--allow-adhoc-dev)
fi

JANUS_SOCKET_PATH="${SOCK_PATH}" \
JANUS_ALLOWLIST_PATH="${ALLOWLIST_PATH}" \
JANUS_AUDIT_LOG_PATH="${AUDIT_LOG}" \
JANUS_ALLOW_ADHOC="${ALLOW_ADHOC_DEV}" \
  "${HOST_BIN}" "${HOST_ARGS[@]}" >/dev/null 2>"${HOST_LOG}" &
HOST_PID=$!

READY=0
for _ in $(seq 1 50); do
  if ! kill -0 "${HOST_PID}" >/dev/null 2>&1; then
    echo "error: JanusHostApp exited prematurely:" >&2
    cat "${HOST_LOG}" >&2 || true
    exit 1
  fi
  if [[ -S "${SOCK_PATH}" ]] && "${CLI_BIN}" health --socket "${SOCK_PATH}" >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 0.1
done

if [[ "${READY}" -ne 1 ]]; then
  echo "error: timed out waiting for JanusHostApp socket at ${SOCK_PATH}" >&2
  cat "${HOST_LOG}" >&2 || true
  exit 1
fi

COMMIT_SHA="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
OS_VERSION="$(sw_vers -productVersion 2>/dev/null || echo unknown)"
OS_BUILD="$(sw_vers -buildVersion 2>/dev/null || echo unknown)"

python3 - "${BUNDLE_DIR}" "${SOCK_PATH}" "${AUDIT_LOG}" "${HOST_PID}" "${ALLOW_ADHOC_DEV}" "${OUT_RECEIPT}" "${COMMIT_SHA}" "${OS_VERSION}" "${OS_BUILD}" <<'PY'
import json
import math
import os
import secrets
import signal
import socket
import struct
import subprocess
import sys
import time

(
    bundle_dir,
    sock_path,
    audit_log,
    host_pid_str,
    allow_adhoc_str,
    out_receipt,
    commit_sha,
    os_version,
    os_build,
) = sys.argv[1:10]

host_pid = int(host_pid_str)
allow_adhoc = allow_adhoc_str == "1"
cli_bin = os.path.join(bundle_dir, "janus")
mcp_bin = os.path.join(bundle_dir, "janus-mcp")

latencies = []
checks = {}
failures = []


def run_cli(args, extra_env=None, timeout=10.0):
    env = os.environ.copy()
    env["JANUS_SOCKET_PATH"] = sock_path
    if extra_env:
        env.update(extra_env)
    t0 = time.monotonic_ns()
    proc = subprocess.run(
        [cli_bin] + args,
        capture_output=True,
        text=True,
        env=env,
        timeout=timeout,
    )
    elapsed_ms = max(1, int((time.monotonic_ns() - t0) / 1_000_000))
    latencies.append(elapsed_ms)
    parsed = None
    out = proc.stdout.strip()
    if out:
        try:
            parsed = json.loads(out)
        except json.JSONDecodeError:
            parsed = None
    return proc.returncode, out, proc.stderr.strip(), parsed, elapsed_ms


def measure_process_counts(pid):
    fds = None
    threads = None
    try:
        p = subprocess.run(
            ["lsof", "-nP", "-p", str(pid)],
            capture_output=True,
            text=True,
            timeout=5.0,
        )
        if p.returncode == 0 and p.stdout.strip():
            fds = max(0, len(p.stdout.splitlines()) - 1)
    except Exception:
        fds = None
    try:
        p = subprocess.run(
            ["ps", "-M", "-p", str(pid)],
            capture_output=True,
            text=True,
            timeout=5.0,
        )
        if p.returncode == 0 and p.stdout.strip():
            threads = max(0, len(p.stdout.splitlines()) - 1)
    except Exception:
        threads = None
    return fds, threads


fds_before, threads_before = measure_process_counts(host_pid)

# 1. janus health --socket ...
rc, out, err, data, ms = run_cli(["health", "--socket", sock_path])
health_payload = ((data or {}).get("payload") or {}).get("value") if isinstance(data, dict) else None
readiness = health_payload.get("readiness") if isinstance(health_payload, dict) else None
reported_session_state = readiness.get("sessionState") if isinstance(readiness, dict) else None
reported_permissions = (
    readiness.get("permissions")
    if isinstance(readiness, dict) and isinstance(readiness.get("permissions"), dict)
    else {}
)
ax_permission_state = reported_permissions.get("Accessibility")
ok_1 = rc == 0 and isinstance(data, dict) and data.get("ok") is True
checks["01_health"] = {
    "passed": ok_1,
    "rc": rc,
    "latency_ms": ms,
    "session_state": reported_session_state,
    "accessibility_state": ax_permission_state,
}
if not ok_1:
    failures.append(f"01_health failed: rc={rc} out={out} err={err}")

# 2. janus capabilities --socket ...
rc, out, err, data, ms = run_cli(["capabilities", "--socket", sock_path])
ok_2 = (
    rc == 0
    and isinstance(data, dict)
    and data.get("ok") is True
    and bool(data.get("policyVersion"))
)
checks["02_capabilities"] = {"passed": ok_2, "rc": rc, "latency_ms": ms}
if not ok_2:
    failures.append(f"02_capabilities failed: rc={rc} out={out} err={err}")

# 3. janus-mcp stdio initialize -> ping -> tools/list -> tools/call parity check
mcp_ok = False
mcp_detail = {}
try:
    env = os.environ.copy()
    env["JANUS_SOCKET_PATH"] = sock_path
    proc = subprocess.Popen(
        [mcp_bin, "--socket", sock_path],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )

    def rpc(req_id, method, params=None):
        msg = {"jsonrpc": "2.0", "method": method}
        if req_id is not None:
            msg["id"] = req_id
        if params is not None:
            msg["params"] = params
        proc.stdin.write(json.dumps(msg) + "\n")
        proc.stdin.flush()
        if req_id is None:
            return None
        line = proc.stdout.readline()
        if not line:
            raise RuntimeError(f"EOF from janus-mcp waiting for {method}")
        return json.loads(line)

    t0 = time.monotonic_ns()
    init_res = rpc(
        1,
        "initialize",
        {
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": {"name": "acceptance-mini", "version": "0.1.0"},
        },
    )
    rpc(None, "notifications/initialized")
    ping_res = rpc(2, "ping")
    list_res = rpc(3, "tools/list")
    tools = (list_res.get("result") or {}).get("tools") or []
    tool_names = [t.get("name") for t in tools if isinstance(t, dict)]

    health_tool = "health" if "health" in tool_names else next((n for n in tool_names if "health" in str(n)), "health")
    title_tool = (
        "test_window.title"
        if "test_window.title" in tool_names
        else ("test_window_title" if "test_window_title" in tool_names else next((n for n in tool_names if "title" in str(n)), "test_window.title"))
    )

    health_call = rpc(4, "tools/call", {"name": health_tool, "arguments": {}})
    title_call = rpc(5, "tools/call", {"name": title_tool, "arguments": {"target": "test_window"}})
    mcp_ms = max(1, int((time.monotonic_ns() - t0) / 1_000_000))
    latencies.append(mcp_ms)

    proc.stdin.close()
    proc.wait(timeout=5)

    health_res = health_call.get("result") or {}
    title_res = title_call.get("result") or {}
    health_sc = health_res.get("structuredContent")
    if not isinstance(health_sc, dict) and health_res.get("content"):
        try:
            health_sc = json.loads(health_res["content"][0]["text"])
        except Exception:
            health_sc = None
    title_sc = title_res.get("structuredContent")
    if not isinstance(title_sc, dict) and title_res.get("content"):
        try:
            title_sc = json.loads(title_res["content"][0]["text"])
        except Exception:
            title_sc = None

    mcp_ok = (
        "result" in init_res
        and "result" in ping_res
        and len(tool_names) >= 2
        and health_res.get("isError") is False
        and isinstance(health_sc, dict)
        and health_sc.get("ok") is True
        and isinstance(title_sc, dict)
        and ("error" in title_sc or title_sc.get("ok") is True)
    )
    mcp_detail = {"passed": mcp_ok, "tools": tool_names, "latency_ms": mcp_ms}
except Exception as exc:
    mcp_detail = {"passed": False, "error": str(exc)}

checks["03_mcp_parity"] = mcp_detail
if not mcp_ok:
    failures.append(f"03_mcp_parity failed: {mcp_detail}")

# 4. Unsigned direct Python AF_UNIX peer rejection
if allow_adhoc:
    checks["04_peer_reject"] = {"passed": True, "skipped": True, "reason": "allow_adhoc_dev"}
else:
    peer_ok = False
    peer_note = ""
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(3.0)
        s.connect(sock_path)
        payload = json.dumps({
            "version": 1,
            "requestId": "acc-unauth-1",
            "operation": "health",
            "deadlineMs": 2000,
        }).encode("utf-8")
        s.sendall(struct.pack(">I", len(payload)) + payload)
        hdr = b""
        while len(hdr) < 4:
            chunk = s.recv(4 - len(hdr))
            if not chunk:
                break
            hdr += chunk
        if len(hdr) < 4:
            peer_ok = True
            peer_note = "connection_closed_without_ok"
        else:
            resp_len = struct.unpack(">I", hdr)[0]
            body = b""
            while len(body) < resp_len:
                chunk = s.recv(resp_len - len(body))
                if not chunk:
                    break
                body += chunk
            resp_json = json.loads(body.decode("utf-8"))
            err_code = (resp_json.get("error") or {}).get("code")
            peer_ok = resp_json.get("ok") is False and err_code == "PEER_REJECTED"
            peer_note = f"err_code={err_code}"
        s.close()
    except (BrokenPipeError, ConnectionResetError, EOFError):
        peer_ok = True
        peer_note = "socket_reset_by_peer"
    except Exception as exc:
        peer_note = f"exception={exc}"
    checks["04_peer_reject"] = {"passed": peer_ok, "note": peer_note}
    if not peer_ok:
        failures.append(f"04_peer_reject failed: {peer_note}")

# 5. test_window.title fast error matches reported session/Accessibility state (never conflate 11 vs 13)
rc, out, err, data, ms = run_cli(["call", "test_window.title", "--target", "test_window", "--socket", sock_path], timeout=6.0)
err_code = ((data or {}).get("error") or {}).get("code") if isinstance(data, dict) else None
expected_code = None
expected_rc = None
ax_grant_present = False
if reported_session_state == "locked_aqua":
    expected_code = "SESSION_LOCKED"
    expected_rc = 12
elif reported_session_state == "gui_absent":
    expected_code = "GUI_ABSENT"
    expected_rc = 12
elif ax_permission_state == "required":
    expected_code = "PERMISSION_REQUIRED"
    expected_rc = 11
elif ax_permission_state == "unknown":
    expected_code = "PERMISSION_UNKNOWN"
    expected_rc = 11
elif ax_permission_state == "granted":
    expected_code = "TARGET_UNAVAILABLE"
    expected_rc = 13
    ax_grant_present = True

ok_5 = (
    expected_code is not None
    and ms < 5000
    and isinstance(data, dict)
    and data.get("ok") is False
    and err_code == expected_code
    and rc == expected_rc
)
checks["05_ungranted_fast_error"] = {
    "passed": ok_5,
    "rc": rc,
    "expected_rc": expected_rc,
    "error_code": err_code,
    "expected_error_code": expected_code,
    "accessibility_state": ax_permission_state,
    "ax_grant_inherited_or_present": ax_grant_present,
    "latency_ms": ms,
}
if not ok_5:
    failures.append(
        f"05_ungranted_fast_error failed: ms={ms} rc={rc} expected_rc={expected_rc} "
        f"err_code={err_code} expected_code={expected_code} ax={ax_permission_state} session={reported_session_state}"
    )

# 6. Audit canary redaction check (with positive control confirming audit log grew)
pre_lines = 0
if os.path.exists(audit_log):
    with open(audit_log, "r", encoding="utf-8", errors="replace") as fh:
        pre_lines = len(fh.read().splitlines())
canary = "JANUS_CANARY_" + secrets.token_hex(12)
rc6, out6, err6, data6, ms6 = run_cli(
    ["call", "test_window.title", "--target", canary, "--socket", sock_path],
    timeout=6.0,
)
err_code_6 = ((data6 or {}).get("error") or {}).get("code") if isinstance(data6, dict) else None
audit_exists = os.path.exists(audit_log)
audit_text = ""
post_lines = 0
if audit_exists:
    with open(audit_log, "r", encoding="utf-8", errors="replace") as fh:
        audit_text = fh.read()
        post_lines = len(audit_text.splitlines())
audit_lines_added = post_lines - pre_lines
canary_hits = audit_text.count(canary)
ok_6 = (
    audit_exists
    and rc6 == 10
    and err_code_6 == "POLICY_DENIED"
    and audit_lines_added >= 1
    and canary_hits == 0
)
checks["06_audit_canary_redaction"] = {
    "passed": ok_6,
    "rc": rc6,
    "error_code": err_code_6,
    "audit_exists": audit_exists,
    "audit_lines_added": audit_lines_added,
    "canary_hits": canary_hits,
    "latency_ms": ms6,
}
if not ok_6:
    failures.append(
        f"06_audit_canary_redaction failed: rc={rc6} err_code={err_code_6} exists={audit_exists} added={audit_lines_added} hits={canary_hits}"
    )

fds_after, threads_after = measure_process_counts(host_pid)
fds_delta = (fds_after - fds_before) if (fds_before is not None and fds_after is not None) else None
threads_delta = (threads_after - threads_before) if (threads_before is not None and threads_after is not None) else None

# 7. Stop host cleanly -> verify janus health fails closed with HOST_UNAVAILABLE (exit 12)
os.kill(host_pid, signal.SIGTERM)
stopped = False
for _ in range(40):
    try:
        os.kill(host_pid, 0)
        time.sleep(0.1)
    except ProcessLookupError:
        stopped = True
        break
if not stopped:
    os.kill(host_pid, signal.SIGKILL)

rc, out, err, data, ms = run_cli(["health", "--socket", sock_path])
err_code_7 = ((data or {}).get("error") or {}).get("code") if isinstance(data, dict) else None
ok_7 = rc == 12 and (err_code_7 == "HOST_UNAVAILABLE" or "HOST_UNAVAILABLE" in out)
checks["07_stop_host_unavailable"] = {"passed": ok_7, "rc": rc, "error_code": err_code_7}
if not ok_7:
    failures.append(f"07_stop_host_unavailable failed: rc={rc} out={out} err={err}")

sorted_lat = sorted(latencies) or [0]
p50 = sorted_lat[int(0.50 * (len(sorted_lat) - 1))]
p95 = sorted_lat[min(len(sorted_lat) - 1, int(math.ceil(0.95 * len(sorted_lat))) - 1)]
max_lat = max(sorted_lat)

session_state = reported_session_state if isinstance(reported_session_state, str) and reported_session_state else "unknown"
prompt_observed = "not_monitored_over_ssh" if os.environ.get("SSH_CONNECTION") else "unknown"

receipt = {
    "schema_version": 1,
    "round_id": time.strftime("mini-%Y%m%d-%H%M%S", time.gmtime()),
    "commit_sha": commit_sha,
    "verifier": "acceptance-mini",
    "os_version": os_version,
    "os_build": os_build,
    "signing_mode": "adhoc_dev" if allow_adhoc else "developer_id_hardened_runtime",
    "bundle_id": "com.lixiaolai.janus.host",
    "team_id": "<redacted>",
    "caller_origin": "ssh_user_domain" if os.environ.get("SSH_CONNECTION") else "aqua_gui",
    "session_state": session_state,
    "ax_grant_inherited_or_present": ax_grant_present,
    "scenario": "tier3_mini_acceptance",
    "expected_nonce_matched": False,
    "prompt_observed": prompt_observed,
    "result_code": "OK" if not failures else "FAIL",
    "latency_ms": {"p50": p50, "p95": p95, "max": max_lat},
    "threads_delta": threads_delta,
    "fds_delta": fds_delta,
    "attribution_subject_verified": not allow_adhoc and bool(checks.get("04_peer_reject", {}).get("passed")),
    "notes": "; ".join(failures) if failures else "all 7 acceptance checks passed",
    "checks": checks,
}

rendered = json.dumps(receipt, indent=2)
if out_receipt:
    parent = os.path.dirname(os.path.abspath(out_receipt))
    if parent:
        os.makedirs(parent, exist_ok=True)
    with open(out_receipt, "w", encoding="utf-8") as fh:
        fh.write(rendered + "\n")

print(rendered)
sys.exit(0 if not failures else 1)
PY
