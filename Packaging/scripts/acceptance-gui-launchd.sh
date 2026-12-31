#!/usr/bin/env bash
set -euo pipefail

DIST_DIR="dist"
OUT_RECEIPT=""
ALLOW_ADHOC_DEV=0
COMMIT_SHA=""

usage() {
  cat <<'USAGE'
Usage: acceptance-gui-launchd.sh [--dist <path>] [--output <receipt.json>] [--commit-sha <sha>] [--allow-adhoc-dev]
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dist)
      [[ $# -ge 2 ]] || { echo "error: --dist requires a value" >&2; exit 2; }
      DIST_DIR="$2"
      shift 2
      ;;
    --output)
      [[ $# -ge 2 ]] || { echo "error: --output requires a value" >&2; exit 2; }
      OUT_RECEIPT="$2"
      shift 2
      ;;
    --commit-sha)
      [[ $# -ge 2 ]] || { echo "error: --commit-sha requires a value" >&2; exit 2; }
      COMMIT_SHA="$2"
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

if [[ ! -d "${DIST_DIR}" ]]; then
  echo "error: dist directory not found: ${DIST_DIR}" >&2
  exit 1
fi
DIST_DIR="$(cd "${DIST_DIR}" && pwd)"

resolve_bin() {
  local primary="$1"
  local fallback="$2"
  if [[ -x "${primary}" ]]; then
    printf '%s' "${primary}"
  elif [[ -x "${fallback}" ]]; then
    printf '%s' "${fallback}"
  else
    return 1
  fi
}

SRC_HOST_APP="${DIST_DIR}/JanusHost.app"
SRC_TEST_APP="${DIST_DIR}/JanusTestTargetApp.app"
SRC_CLI="$(resolve_bin "${DIST_DIR}/janus" "${DIST_DIR}/bin/janus")"
SRC_MCP="$(resolve_bin "${DIST_DIR}/janus-mcp" "${DIST_DIR}/bin/janus-mcp")"
SRC_LAUNCHER="$(resolve_bin "${DIST_DIR}/janus-launcher" "${DIST_DIR}/bin/janus-launcher")"

for req in "${SRC_HOST_APP}/Contents/MacOS/JanusHostApp" "${SRC_TEST_APP}/Contents/MacOS/JanusTestTargetApp" "${SRC_CLI}" "${SRC_MCP}" "${SRC_LAUNCHER}"; do
  if [[ ! -x "${req}" ]]; then
    echo "error: missing required executable: ${req}" >&2
    exit 1
  fi
done

UID_VAL="$(id -u)"
if ! launchctl print "gui/${UID_VAL}" >/dev/null 2>&1; then
  echo "error: gui/${UID_VAL} Aqua session unavailable on this host" >&2
  exit 1
fi

ACC_BASE="${HOME}/Library/Application Support/Janus"
CREATED_ACC_BASE=0
if [[ ! -d "${ACC_BASE}" ]]; then
  CREATED_ACC_BASE=1
fi
mkdir -p "${ACC_BASE}"
chmod 700 "${ACC_BASE}"

RAND_TAG="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
HOST_LABEL="com.lixiaolai.janus.host.acc.${RAND_TAG}"
TARGET_LABEL="com.lixiaolai.janus.testtarget.acc.${RAND_TAG}"
TMP_ROOT=""
TARGET_PID=""
HOST_LOADED=0
TARGET_LOADED=0

cleanup() {
  if [[ "${TARGET_LOADED}" -eq 1 ]]; then
    launchctl bootout "gui/${UID_VAL}/${TARGET_LABEL}" >/dev/null 2>&1 || true
    TARGET_LOADED=0
  fi
  if [[ -n "${TARGET_PID}" ]] && kill -0 "${TARGET_PID}" >/dev/null 2>&1; then
    kill -CONT "${TARGET_PID}" >/dev/null 2>&1 || true
    kill -TERM "${TARGET_PID}" >/dev/null 2>&1 || true
  fi
  if [[ "${HOST_LOADED}" -eq 1 ]]; then
    launchctl bootout "gui/${UID_VAL}/${HOST_LABEL}" >/dev/null 2>&1 || true
    HOST_LOADED=0
  fi
  if [[ -n "${WS_BASE:-}" && -d "${WS_BASE}" ]]; then
    rm -rf "${WS_BASE}"
  fi
  if [[ -n "${TMP_ROOT}" && -d "${TMP_ROOT}" ]]; then
    rm -rf "${TMP_ROOT}"
  fi
  if [[ "${CREATED_ACC_BASE}" -eq 1 ]]; then
    rmdir "${ACC_BASE}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

TMP_ROOT="$(mktemp -d "${ACC_BASE}/gui-acc.${RAND_TAG}.XXXXXX")"
chmod 700 "${TMP_ROOT}"
STAGE_BIN="${TMP_ROOT}/bin"
mkdir -p "${STAGE_BIN}"
chmod 700 "${STAGE_BIN}"

cp -R "${SRC_HOST_APP}" "${TMP_ROOT}/JanusHost.app"
cp -R "${SRC_TEST_APP}" "${TMP_ROOT}/JanusTestTargetApp.app"
cp -f "${SRC_CLI}" "${STAGE_BIN}/janus"
cp -f "${SRC_MCP}" "${STAGE_BIN}/janus-mcp"
cp -f "${SRC_LAUNCHER}" "${STAGE_BIN}/janus-launcher"
chmod 755 "${STAGE_BIN}/janus" "${STAGE_BIN}/janus-mcp" "${STAGE_BIN}/janus-launcher"

HOST_BIN="${TMP_ROOT}/JanusHost.app/Contents/MacOS/JanusHostApp"
TEST_BIN="${TMP_ROOT}/JanusTestTargetApp.app/Contents/MacOS/JanusTestTargetApp"
CLI_BIN="${STAGE_BIN}/janus"
MCP_BIN="${STAGE_BIN}/janus-mcp"
LAUNCHER_BIN="${STAGE_BIN}/janus-launcher"

SOCK_PATH="${TMP_ROOT}/j.sock"
if [[ ${#SOCK_PATH} -ge 104 ]]; then
  echo "error: staged socket path exceeds 103 bytes (${#SOCK_PATH})" >&2
  exit 1
fi

WS_BASE="$(mktemp -d "${TMPDIR:-/tmp}/janus-acc-ws.${RAND_TAG}.XXXXXX")"
chmod 700 "${WS_BASE}"
mkdir -p "${WS_BASE}/ws"
chmod 700 "${WS_BASE}/ws"
WS_ROOT="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "${WS_BASE}/ws")"

ALLOWLIST_PATH="${TMP_ROOT}/allowlist.json"
AUDIT_LOG="${TMP_ROOT}/audit.log"
HOST_PLIST="${TMP_ROOT}/${HOST_LABEL}.plist"
TARGET_PLIST="${TMP_ROOT}/${TARGET_LABEL}.plist"
TITLE_FILE="${TMP_ROOT}/target-title.txt"

python3 - "${ALLOWLIST_PATH}" "${WS_ROOT}" <<'PY'
import json, os, sys
allowlist_path, ws_root = sys.argv[1:3]
cfg = {
    "version": 1,
    "policyVersion": "v1-gui-launchd",
    "targets": [
        {
            "id": "test_window",
            "bundleIdentifier": "com.lixiaolai.janus.test-target",
            "allowedOperations": ["test_window.title", "ax.tree", "windows.list", "capture", "input.send"],
            "allowSyntheticInput": True,
        },
        {
            "id": "workspace_acc",
            "bundleIdentifier": "com.lixiaolai.janus.test-target",
            "allowedOperations": ["workspace.read", "workspace.write", "workspace.list", "workspace.stat"],
            "workspaceRoots": [ws_root],
        },
    ],
}
fd = os.open(allowlist_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    os.fchmod(fd, 0o600)
    os.write(fd, json.dumps(cfg).encode("utf-8"))
finally:
    os.close(fd)
PY
chmod 600 "${ALLOWLIST_PATH}"
: > "${AUDIT_LOG}"
chmod 600 "${AUDIT_LOG}"

python3 - "${HOST_PLIST}" "${HOST_LABEL}" "${HOST_BIN}" "${SOCK_PATH}" "${ALLOWLIST_PATH}" "${AUDIT_LOG}" "${ALLOW_ADHOC_DEV}" <<'PY'
import pathlib
import plistlib
import sys

dst, label, host_bin, sock_path, allowlist_path, audit_log, allow_adhoc = sys.argv[1:8]
args = [
    host_bin,
    "--daemon-only",
    "--socket", sock_path,
    "--allowlist", allowlist_path,
    "--audit-log", audit_log,
]
if allow_adhoc == "1":
    args.append("--allow-adhoc-dev")

plist = {
    "Label": label,
    "ProgramArguments": args,
    "LimitLoadToSessionType": "Aqua",
    "ProcessType": "Interactive",
    "KeepAlive": {"SuccessfulExit": False},
    "RunAtLoad": True,
    "Umask": 63,
}
with pathlib.Path(dst).open("wb") as fh:
    plistlib.dump(plist, fh, sort_keys=True)
PY
plutil -lint "${HOST_PLIST}" >/dev/null

launchctl bootstrap "gui/${UID_VAL}" "${HOST_PLIST}"
HOST_LOADED=1

READY=0
for _ in $(seq 1 60); do
  if [[ -S "${SOCK_PATH}" ]] && "${CLI_BIN}" health --socket "${SOCK_PATH}" >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 0.1
done
if [[ "${READY}" -ne 1 ]]; then
  echo "error: JanusHost LaunchAgent failed to become ready in gui/${UID_VAL}" >&2
  exit 1
fi

if [[ -z "${COMMIT_SHA}" ]]; then
  COMMIT_SHA="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
fi
OS_VERSION="$(sw_vers -productVersion 2>/dev/null || echo unknown)"
OS_BUILD="$(sw_vers -buildVersion 2>/dev/null || echo unknown)"

python3 - \
  "${TMP_ROOT}" \
  "${UID_VAL}" \
  "${HOST_LABEL}" \
  "${TARGET_LABEL}" \
  "${TARGET_PLIST}" \
  "${TEST_BIN}" \
  "${TITLE_FILE}" \
  "${HOST_BIN}" \
  "${CLI_BIN}" \
  "${MCP_BIN}" \
  "${LAUNCHER_BIN}" \
  "${ALLOWLIST_PATH}" \
  "${WS_ROOT}" \
  "${AUDIT_LOG}" \
  "${SOCK_PATH}" \
  "${ALLOW_ADHOC_DEV}" \
  "${OUT_RECEIPT}" \
  "${COMMIT_SHA}" \
  "${OS_VERSION}" \
  "${OS_BUILD}" <<'PY'
import hashlib
import json
import math
import os
import plistlib
import re
import secrets
import signal
import socket
import stat
import struct
import subprocess
import sys
import time

(
    tmp_root,
    uid_val,
    host_label,
    target_label,
    target_plist,
    test_bin,
    title_file,
    host_bin,
    cli_bin,
    mcp_bin,
    launcher_bin,
    allowlist_path,
    ws_root,
    audit_log,
    sock_path,
    allow_adhoc_str,
    out_receipt,
    commit_sha,
    os_version,
    os_build,
) = sys.argv[1:21]

allow_adhoc = allow_adhoc_str == "1"
checks = {}
failures = []
latencies = []


def run_cli(args, timeout=10.0):
    env = os.environ.copy()
    env["JANUS_SOCKET_PATH"] = sock_path
    t0 = time.monotonic_ns()
    proc = subprocess.run([cli_bin] + args, capture_output=True, text=True, env=env, timeout=timeout)
    ms = max(1, int((time.monotonic_ns() - t0) / 1_000_000))
    latencies.append(ms)
    parsed = None
    out = proc.stdout.strip()
    if out:
        try:
            parsed = json.loads(out)
        except json.JSONDecodeError:
            parsed = None
    return proc.returncode, parsed, ms


def measure_counts(pid):
    fds = None
    threads = None
    try:
        p = subprocess.run(["lsof", "-nP", "-p", str(pid)], capture_output=True, text=True, timeout=5.0)
        if p.returncode == 0 and p.stdout.strip():
            fds = max(0, len(p.stdout.splitlines()) - 1)
    except Exception:
        pass
    try:
        p = subprocess.run(["ps", "-M", "-p", str(pid)], capture_output=True, text=True, timeout=5.0)
        if p.returncode == 0 and p.stdout.strip():
            threads = max(0, len(p.stdout.splitlines()) - 1)
    except Exception:
        pass
    return fds, threads


# 1. launchctl print + --agent-status + redacted sfltool dumpbtm summary
lc = subprocess.run(
    ["launchctl", "print", f"gui/{uid_val}/{host_label}"],
    capture_output=True,
    text=True,
    timeout=10.0,
)
lc_out = lc.stdout or ""
lc_running = lc.returncode == 0 and "state = running" in lc_out
lc_domain_ok = f"gui/{uid_val}" in lc_out
pid_match = re.search(r"\bpid\s*=\s*(\d+)", lc_out)
host_pid = int(pid_match.group(1)) if pid_match else None

agent_proc = subprocess.run([host_bin, "--agent-status"], capture_output=True, text=True, timeout=10.0)
agent_status = None
try:
    agent_status = json.loads(agent_proc.stdout.strip())
except Exception:
    agent_status = None

btm_present = False
btm_entries = None
btm_rc = None
btm_timed_out = False
try:
    btm = subprocess.run(["sfltool", "dumpbtm"], capture_output=True, text=True, timeout=10.0)
    btm_rc = btm.returncode
    if btm.returncode == 0:
        lines = btm.stdout.splitlines()
        btm_entries = len(lines)
        btm_present = any("com.lixiaolai.janus.host" in line for line in lines)
except subprocess.TimeoutExpired:
    btm_timed_out = True
except Exception:
    pass

ok_1 = lc_running and lc_domain_ok and isinstance(agent_status, dict) and "status" in agent_status
checks["01_launchd_registration"] = {
    "passed": ok_1,
    "launchd_running": lc_running,
    "domain_aqua_gui": lc_domain_ok,
    "agent_status": (agent_status or {}).get("status"),
    "agent_supported": (agent_status or {}).get("supported"),
    "btm_lines": btm_entries,
    "btm_rc": btm_rc,
    "btm_timed_out": btm_timed_out,
    "btm_janus_present": btm_present,
}
if not ok_1:
    failures.append("01_launchd_registration failed")

# 2. janus health
rc, health_data, health_ms = run_cli(["health", "--socket", sock_path])
health_val = ((health_data or {}).get("payload") or {}).get("value") if isinstance(health_data, dict) else None
readiness = health_val.get("readiness") if isinstance(health_val, dict) else None
session_state = readiness.get("sessionState") if isinstance(readiness, dict) else None
perms = readiness.get("permissions") if isinstance(readiness, dict) and isinstance(readiness.get("permissions"), dict) else {}
ax_state = perms.get("Accessibility")
host_version = health_val.get("hostVersion") if isinstance(health_val, dict) else None
totp_enrolled = health_val.get("totpEnrolled") if isinstance(health_val, dict) else None
active_leases = health_val.get("activeElevationLeases") if isinstance(health_val, dict) else None
ok_2 = (
    rc == 0
    and isinstance(health_data, dict)
    and health_data.get("ok") is True
    and host_version == "0.4.0"
    and isinstance(totp_enrolled, bool)
    and isinstance(active_leases, int)
)
checks["02_health"] = {
    "passed": ok_2,
    "rc": rc,
    "host_version": host_version,
    "totp_enrolled": totp_enrolled,
    "active_elevation_leases": active_leases,
    "session_state": session_state,
    "accessibility_state": ax_state,
    "latency_ms": health_ms,
}
if not ok_2:
    failures.append(f"02_health failed: rc={rc} ver={host_version} totp={totp_enrolled} leases={active_leases}")

# 3. Scenario 1: Ungranted TCC Proof (PERMISSION_REQUIRED + /usr/bin/log rc==0 + AUTHREQ_PROMPTING == 0)
prompting_hits = None
log_rc = None
log_timed_out = False
if ax_state != "granted":
    rc3, data3, ms3 = run_cli(["call", "test_window.title", "--target", "test_window", "--socket", sock_path], timeout=6.0)
    err_code3 = ((data3 or {}).get("error") or {}).get("code") if isinstance(data3, dict) else None
    try:
        log_proc = subprocess.run(
            ["/usr/bin/log", "show", "--last", "2m", "--style", "compact", "--predicate", 'subsystem == "com.apple.TCC"'],
            capture_output=True,
            text=True,
            timeout=15.0,
        )
        log_rc = log_proc.returncode
        if log_proc.returncode == 0:
            prompting_hits = sum(
                1
                for line in log_proc.stdout.splitlines()
                if "AUTHREQ_PROMPTING" in line
                and ("com.lixiaolai.janus.host" in line or "JanusHostApp" in line)
            )
    except subprocess.TimeoutExpired:
        log_timed_out = True
    except Exception:
        prompting_hits = None
    log_readable = log_rc == 0 and prompting_hits is not None
    ok_3 = rc3 == 11 and err_code3 == "PERMISSION_REQUIRED" and log_readable and prompting_hits == 0
    checks["03_ungranted_tcc_proof"] = {
        "passed": ok_3,
        "rc": rc3,
        "error_code": err_code3,
        "authreq_prompting_count": prompting_hits,
        "tcc_log_rc": log_rc,
        "tcc_log_timed_out": log_timed_out,
        "tcc_log_readable": log_readable,
        "latency_ms": ms3,
    }
    if not ok_3:
        failures.append(
            f"03_ungranted_tcc_proof failed: rc={rc3} err={err_code3} log_rc={log_rc} timed_out={log_timed_out} prompts={prompting_hits}"
        )
else:
    checks["03_ungranted_tcc_proof"] = {
        "passed": True,
        "skipped": True,
        "ax_grant_present": True,
    }

# 4. Live target + SIGSTOP 100-call flood
fds_before, threads_before = measure_counts(host_pid) if host_pid else (None, None)
nonce = "JANUS_ACC_" + secrets.token_hex(8)
with open(title_file, "w", encoding="utf-8") as fh:
    fh.write(nonce + "\n")

target_plist_obj = {
    "Label": target_label,
    "ProgramArguments": [test_bin, "--title-file", title_file],
    "LimitLoadToSessionType": "Aqua",
    "ProcessType": "Interactive",
    "RunAtLoad": True,
    "KeepAlive": False,
}
with open(target_plist, "wb") as fh:
    plistlib.dump(target_plist_obj, fh, sort_keys=True)

target_loaded = False
target_pid = None
flood_health_lats = []
flood_codes = {}
ok_4 = False
nonce_matched = False
real_ax_hang = False

try:
    boot_t = subprocess.run(["launchctl", "bootstrap", f"gui/{uid_val}", target_plist], capture_output=True, text=True, timeout=10.0)
    target_loaded = boot_t.returncode == 0
    for _ in range(50):
        tp = subprocess.run(["launchctl", "print", f"gui/{uid_val}/{target_label}"], capture_output=True, text=True, timeout=5.0)
        m = re.search(r"\bpid\s*=\s*(\d+)", tp.stdout or "")
        if m:
            target_pid = int(m.group(1))
            break
        time.sleep(0.1)

    if target_pid is not None:
        for _ in range(15):
            t_rc, t_data, _ = run_cli(["call", "test_window.title", "--target", "test_window", "--socket", sock_path], timeout=6.0)
            t_val = ((t_data or {}).get("payload") or {}).get("value") if isinstance(t_data, dict) else None
            if t_rc == 0 and isinstance(t_val, dict) and t_val.get("title") == nonce:
                nonce_matched = True
                break
            if ax_state != "granted":
                break
            time.sleep(0.2)
        _ = run_cli(["call", "ax.tree", "--target", "test_window", "--socket", sock_path], timeout=6.0)

        os.kill(target_pid, signal.SIGSTOP)
        real_ax_hang = ax_state == "granted"
        for i in range(100):
            c_rc, c_data, _ = run_cli(["call", "test_window.title", "--target", "test_window", "--socket", sock_path], timeout=6.0)
            c_code = ((c_data or {}).get("error") or {}).get("code") if isinstance(c_data, dict) else None
            key = c_code or f"rc_{c_rc}"
            flood_codes[key] = flood_codes.get(key, 0) + 1
            if i % 10 == 0:
                h_rc, h_data, h_ms = run_cli(["health", "--socket", sock_path], timeout=5.0)
                if h_rc == 0 and isinstance(h_data, dict) and h_data.get("ok") is True:
                    flood_health_lats.append(h_ms)
        os.kill(target_pid, signal.SIGCONT)
finally:
    if target_pid is not None:
        try:
            os.kill(target_pid, signal.SIGCONT)
        except OSError:
            pass
    if target_loaded:
        subprocess.run(["launchctl", "bootout", f"gui/{uid_val}/{target_label}"], capture_output=True, timeout=10.0)

fds_after, threads_after = measure_counts(host_pid) if host_pid else (None, None)
fds_delta = (fds_after - fds_before) if (fds_before is not None and fds_after is not None) else None
threads_delta = (threads_after - threads_before) if (threads_before is not None and threads_after is not None) else None

sorted_h = sorted(flood_health_lats) or [0]
health_p95 = sorted_h[min(len(sorted_h) - 1, int(math.ceil(0.95 * len(sorted_h))) - 1)]
fd_ok = fds_delta is None or fds_delta <= 4
thr_ok = threads_delta is None or threads_delta <= 4
ok_4 = target_pid is not None and len(flood_health_lats) >= 10 and health_p95 < 50 and fd_ok and thr_ok
if ax_state == "granted":
    ok_4 = ok_4 and nonce_matched and ("DEADLINE_EXCEEDED" in flood_codes or "TARGET_DEGRADED" in flood_codes)

checks["04_live_target_sigstop_flood"] = {
    "passed": ok_4,
    "target_started": target_pid is not None,
    "ax_granted": ax_state == "granted",
    "real_ax_hang_exercised": real_ax_hang,
    "expected_nonce_matched": nonce_matched,
    "flood_code_counts": flood_codes,
    "health_p95_ms": health_p95,
    "threads_delta": threads_delta,
    "fds_delta": fds_delta,
}
if not ok_4:
    failures.append(f"04_live_target_sigstop_flood failed: p95={health_p95} fds_delta={fds_delta} threads_delta={threads_delta}")

# 5. MCP parity & unsigned peer rejection
mcp_ok = False
try:
    env = os.environ.copy()
    env["JANUS_SOCKET_PATH"] = sock_path
    proc = subprocess.Popen([mcp_bin, "--socket", sock_path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)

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
            raise RuntimeError("EOF from janus-mcp")
        return json.loads(line)

    init_res = rpc(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "gui-acc", "version": "0.1.0"}})
    rpc(None, "notifications/initialized")
    list_res = rpc(2, "tools/list")
    tools = (list_res.get("result") or {}).get("tools") or []
    tool_names = [t.get("name") for t in tools if isinstance(t, dict)]
    health_tool = "health" if "health" in tool_names else "health"
    call_res = rpc(3, "tools/call", {"name": health_tool, "arguments": {}})
    proc.stdin.close()
    proc.wait(timeout=5)
    mcp_ok = "result" in init_res and len(tool_names) >= 2 and (call_res.get("result") or {}).get("isError") is False
except Exception:
    mcp_ok = False

peer_ok = False
peer_note = ""
if allow_adhoc:
    peer_ok = True
    peer_note = "skipped_allow_adhoc_dev"
else:
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(3.0)
        s.connect(sock_path)
        payload = json.dumps({"version": 1, "requestId": "gui-unauth-1", "operation": "health", "deadlineMs": 2000}).encode("utf-8")
        s.sendall(struct.pack(">I", len(payload)) + payload)
        hdr = b""
        while len(hdr) < 4:
            chunk = s.recv(4 - len(hdr))
            if not chunk:
                break
            hdr += chunk
        if len(hdr) < 4:
            peer_ok = True
            peer_note = "connection_closed"
        else:
            resp_len = struct.unpack(">I", hdr)[0]
            body = b""
            while len(body) < resp_len:
                chunk = s.recv(resp_len - len(body))
                if not chunk:
                    break
                body += chunk
            err_code = ((json.loads(body.decode("utf-8"))).get("error") or {}).get("code")
            peer_ok = err_code == "PEER_REJECTED"
            peer_note = str(err_code)
        s.close()
    except (BrokenPipeError, ConnectionResetError, EOFError):
        peer_ok = True
        peer_note = "socket_reset"
    except Exception:
        peer_ok = False
        peer_note = "exception"

ok_5 = mcp_ok and peer_ok
checks["05_mcp_and_peer_reject"] = {"passed": ok_5, "mcp_ok": mcp_ok, "peer_ok": peer_ok, "peer_note": peer_note}
if not ok_5:
    failures.append(f"05_mcp_and_peer_reject failed: mcp={mcp_ok} peer={peer_ok}")

# 7. v0.3.0 flock dual-instance rejection + CLI onboarding (--help, allowlist init|add|check, doctor)
flock_second_rc = None
flock_sock_intact = False
try:
    p2 = subprocess.run(
        [host_bin, "--daemon-only", "--socket", sock_path, "--allowlist", allowlist_path, "--audit-log", audit_log],
        capture_output=True,
        text=True,
        timeout=10.0,
    )
    flock_second_rc = p2.returncode
    flock_sock_intact = os.path.exists(sock_path) and stat.S_ISSOCK(os.stat(sock_path).st_mode)
except Exception:
    flock_second_rc = None

p_help = subprocess.run([cli_bin, "--help"], capture_output=True, text=True, timeout=10.0)
help_ok = p_help.returncode == 0 and bool((p_help.stdout or "").strip())

cli_al = os.path.join(tmp_root, "cli-allowlist.json")
p_init = subprocess.run([cli_bin, "allowlist", "init", "--path", cli_al], capture_output=True, text=True, timeout=10.0)
init_ok = p_init.returncode == 0 and os.path.isfile(cli_al) and ((os.stat(cli_al).st_mode & 0o777) == 0o600)
p_add = subprocess.run(
    [cli_bin, "allowlist", "add", "--id", "acc_added", "--bundle", "com.example.Added", "--ops", "test_window.title,workspace.read", "--path", cli_al],
    capture_output=True,
    text=True,
    timeout=10.0,
)
add_ok = p_add.returncode == 0
p_chk = subprocess.run([cli_bin, "allowlist", "check", "--path", cli_al], capture_output=True, text=True, timeout=10.0)
chk_obj = json.loads(p_chk.stdout.strip()) if p_chk.stdout.strip() else {}
chk_ok = p_chk.returncode == 0 and chk_obj.get("ok") is True

doc_rc, doc_data, _ = run_cli(["doctor", "--socket", sock_path, "--allowlist", allowlist_path], timeout=10.0)
doc_health = (((doc_data or {}).get("health") or {}).get("payload") or {}).get("value") if isinstance(doc_data, dict) else None
doc_tids = doc_health.get("targetIds") if isinstance(doc_health, dict) else None
doc_ok = doc_rc == 0 and isinstance(doc_data, dict) and doc_data.get("ok") is True and doc_data.get("socketPresent") is True and isinstance(doc_tids, list) and "test_window" in doc_tids

ok_7 = (flock_second_rc is not None and flock_second_rc != 0 and flock_sock_intact and help_ok and init_ok and add_ok and chk_ok and doc_ok)
checks["07_v030_flock_and_cli_onboarding"] = {
    "passed": ok_7,
    "flock_second_rc": flock_second_rc,
    "flock_socket_intact": flock_sock_intact,
    "help_ok": help_ok,
    "allowlist_init_ok": init_ok,
    "allowlist_add_ok": add_ok,
    "allowlist_check_ok": chk_ok,
    "doctor_ok": doc_ok,
}
if not ok_7:
    failures.append(f"07_v030_flock_and_cli_onboarding failed: flock_rc={flock_second_rc} help={help_ok} init={init_ok} add={add_ok} chk={chk_ok} doc={doc_ok}")

# 8. v0.3.0 workspace.list / workspace.stat + .env / .git / Library/Application Support/Janus denial
import base64
probe_bytes = b"janus-v030-acc-probe\n"
probe_b64 = base64.b64encode(probe_bytes).decode("ascii")
probe_sha = hashlib.sha256(probe_bytes).hexdigest()
w_rc, w_data, _ = run_cli(["call", "workspace.write", "--target", "workspace_acc", "--root", ws_root, "--path", "probe.txt", "--content-base64", probe_b64, "--socket", sock_path])
l_rc, l_data, _ = run_cli(["call", "workspace.list", "--target", "workspace_acc", "--root", ws_root, "--path", ".", "--socket", sock_path])
l_entries = [e.get("name") for e in ((((l_data or {}).get("payload") or {}).get("value") or {}).get("entries") or []) if isinstance(e, dict)]
st_rc, st_data, _ = run_cli(["call", "workspace.stat", "--target", "workspace_acc", "--root", ws_root, "--path", "probe.txt", "--socket", sock_path])
st_val = ((st_data or {}).get("payload") or {}).get("value") or {}

with open(os.path.join(ws_root, ".env"), "w", encoding="utf-8") as fh:
    fh.write("DENY_FIXTURE=1\n")
os.makedirs(os.path.join(ws_root, ".git"), exist_ok=True)
with open(os.path.join(ws_root, ".git", "config"), "w", encoding="utf-8") as fh:
    fh.write("[core]\n")
os.makedirs(os.path.join(ws_root, "Library", "Application Support", "Janus"), exist_ok=True)
with open(os.path.join(ws_root, "Library", "Application Support", "Janus", "allowlist.json"), "w", encoding="utf-8") as fh:
    fh.write("{}\n")

sens_ok = True
for rel_p in [".env", ".git/config", "Library/Application Support/Janus/allowlist.json"]:
    s_rc, s_data, _ = run_cli(["call", "workspace.read", "--target", "workspace_acc", "--root", ws_root, "--path", rel_p, "--socket", sock_path])
    s_err = (s_data or {}).get("error") or {}
    if not (s_rc == 10 and s_err.get("code") == "POLICY_DENIED" and s_err.get("detailCode") == "sensitive_path_forbidden"):
        sens_ok = False

ok_8 = (
    w_rc == 0
    and l_rc == 0
    and "probe.txt" in l_entries
    and st_rc == 0
    and st_val.get("isRegularFile") is True
    and st_val.get("sha256") == probe_sha
    and sens_ok
)
checks["08_v030_workspace_and_denials"] = {
    "passed": ok_8,
    "list_ok": l_rc == 0 and "probe.txt" in l_entries,
    "stat_ok": st_rc == 0 and st_val.get("sha256") == probe_sha,
    "sensitive_denied_ok": sens_ok,
}
if not ok_8:
    failures.append(f"08_v030_workspace_and_denials failed: w={w_rc} l={l_rc} st={st_rc} sens={sens_ok}")

# 9. v0.3.0 windows.list, capture --out, and input.send bounds denial
wl_rc, wl_data, _ = run_cli(["call", "windows.list", "--target", "test_window", "--socket", sock_path])
wl_err = ((wl_data or {}).get("error") or {}).get("code") if isinstance(wl_data, dict) else None
wl_ok = (wl_rc == 0 and ((wl_data or {}).get("payload") or {}).get("type") == "windows_list") or (wl_rc == 11 and wl_err == "PERMISSION_REQUIRED")

cap_out = os.path.join(tmp_root, "capture.png")
cap_rc, cap_data, _ = run_cli(["call", "capture", "--target", "test_window", "--out", cap_out, "--socket", sock_path])
cap_err = ((cap_data or {}).get("error") or {}).get("code") if isinstance(cap_data, dict) else None
if cap_rc == 0 and isinstance(cap_data, dict) and cap_data.get("ok") is True and os.path.isfile(cap_out):
    with open(cap_out, "rb") as fh:
        cap_ok = fh.read(8).startswith(b"\x89PNG\r\n\x1a\n")
else:
    cap_ok = (cap_rc in (11, 13) and cap_err in ("PERMISSION_REQUIRED", "TARGET_UNAVAILABLE") and not os.path.exists(cap_out))

in_rc, in_data, _ = run_cli(["call", "input.send", "--target", "test_window", "--action", "click", "--x", "16000", "--y", "16000", "--socket", sock_path])
in_err = (in_data or {}).get("error") or {}
in_code = in_err.get("code")
in_ok = (in_rc == 10 and in_code == "POLICY_DENIED") or (in_rc == 11 and in_code == "PERMISSION_REQUIRED") or (in_rc == 13 and in_code == "TARGET_UNAVAILABLE")

ok_9 = wl_ok and cap_ok and in_ok
checks["09_v030_windows_capture_input"] = {
    "passed": ok_9,
    "windows_list_ok": wl_ok,
    "capture_out_ok": cap_ok,
    "input_bounds_or_gate_ok": in_ok,
    "input_error_code": in_code,
    "input_detail_code": in_err.get("detailCode"),
}
if not ok_9:
    failures.append(f"09_v030_windows_capture_input failed: wl={wl_ok} cap={cap_ok} in={in_ok}")

# 10. v0.3.0 janus-launcher list & check
with open("/usr/bin/true", "rb") as fh:
    true_sha = hashlib.sha256(fh.read()).hexdigest()
launcher_al = os.path.join(tmp_root, "launcher-allowlist.json")
fd = os.open(launcher_al, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    os.fchmod(fd, 0o600)
    os.write(fd, json.dumps({
        "version": 1,
        "entries": [{"id": "true_ok", "executablePath": "/usr/bin/true", "expectedSHA256": true_sha}],
    }).encode("utf-8"))
finally:
    os.close(fd)
pl_list = subprocess.run([launcher_bin, "list", "--allowlist", launcher_al], capture_output=True, text=True, timeout=10.0)
ol_list = json.loads(pl_list.stdout.strip()) if pl_list.stdout.strip() else {}
pl_chk = subprocess.run([launcher_bin, "check", "--allowlist", launcher_al], capture_output=True, text=True, timeout=10.0)
ol_chk = json.loads(pl_chk.stdout.strip()) if pl_chk.stdout.strip() else {}
ok_10 = (pl_list.returncode == 0 and ol_list.get("ok") is True and pl_chk.returncode == 0 and ol_chk.get("ok") is True)
checks["10_v030_launcher_check_list"] = {
    "passed": ok_10,
    "list_ok": pl_list.returncode == 0 and ol_list.get("ok") is True,
    "check_ok": pl_chk.returncode == 0 and ol_chk.get("ok") is True,
}
if not ok_10:
    failures.append("10_v030_launcher_check_list failed")

# 11. v0.4.0 elevation.status, promptless tcc.inspect, and step-up fail-closed tcc.reset
el_rc, el_data, _ = run_cli(["call", "elevation.status", "--socket", sock_path])
el_payload = (el_data or {}).get("payload") if isinstance(el_data, dict) else None
el_val = (el_payload or {}).get("value") if isinstance(el_payload, dict) else None
el_ok = (
    el_rc == 0
    and isinstance(el_data, dict)
    and el_data.get("ok") is True
    and isinstance(el_payload, dict)
    and el_payload.get("type") == "elevation_status"
    and isinstance(el_val, dict)
    and isinstance(el_val.get("totpEnrolled"), bool)
    and isinstance(el_val.get("lockedOut"), bool)
    and isinstance(el_val.get("activeLeases"), list)
)

tcc_rc, tcc_data, _ = run_cli(["call", "tcc.inspect", "--socket", sock_path])
tcc_code = None
tcc_detail_code = None
if tcc_rc == 0 and isinstance(tcc_data, dict) and tcc_data.get("ok") is True:
    tcc_payload = tcc_data.get("payload") or {}
    tcc_val = tcc_payload.get("value") or {}
    tcc_code = "OK"
    tcc_ok = (tcc_payload.get("type") == "tcc_inspect" and tcc_val.get("readOnly") is True)
else:
    tcc_err = (tcc_data or {}).get("error") or {}
    tcc_code = tcc_err.get("code")
    tcc_detail_code = tcc_err.get("detailCode")
    tcc_ok = (
        tcc_rc == 11
        and tcc_code == "PERMISSION_REQUIRED"
        and tcc_detail_code == "fda_required"
    )

post_tcc_prompting_hits = None
post_tcc_log_rc = None
post_tcc_log_timed_out = False
try:
    post_log_proc = subprocess.run(
        ["/usr/bin/log", "show", "--last", "2m", "--style", "compact", "--predicate", 'subsystem == "com.apple.TCC"'],
        capture_output=True,
        text=True,
        timeout=15.0,
    )
    post_tcc_log_rc = post_log_proc.returncode
    if post_log_proc.returncode == 0:
        post_tcc_prompting_hits = sum(
            1
            for line in post_log_proc.stdout.splitlines()
            if "AUTHREQ_PROMPTING" in line
            and ("com.lixiaolai.janus.host" in line or "JanusHostApp" in line)
        )
except subprocess.TimeoutExpired:
    post_tcc_log_timed_out = True
except Exception:
    post_tcc_prompting_hits = None
post_tcc_log_readable = post_tcc_log_rc == 0 and post_tcc_prompting_hits is not None

reset_rc, reset_data, _ = run_cli(["call", "tcc.reset", "--socket", sock_path])
reset_err = (reset_data or {}).get("error") or {}
reset_code = reset_err.get("code")
reset_detail_code = reset_err.get("detailCode")
reset_ok = (
    reset_rc in (10, 11, 14)
    and isinstance(reset_data, dict)
    and reset_data.get("ok") is False
    and reset_code in ("PERMISSION_REQUIRED", "POLICY_DENIED", "TARGET_DEGRADED")
    and reset_detail_code != "capability_not_registered"
    and reset_detail_code in (
        "totp_not_enrolled",
        "step_up_required",
        "totp_locked_out",
        "totp_invalid",
        "totp_replayed",
        "totp_code_required",
        "totp_seed_unavailable",
        "lease_invalid_or_expired",
    )
)

ok_11 = el_ok and tcc_ok and reset_ok and post_tcc_log_readable and post_tcc_prompting_hits == 0
checks["11_v040_elevation_and_tcc"] = {
    "passed": ok_11,
    "elevation_status_ok": el_ok,
    "tcc_inspect_ok": tcc_ok,
    "tcc_inspect_code": tcc_code,
    "tcc_inspect_detail_code": tcc_detail_code,
    "tcc_reset_stepup_denied_ok": reset_ok,
    "tcc_reset_code": reset_code,
    "tcc_reset_detail_code": reset_detail_code,
    "post_tcc_inspect_authreq_prompting_count": post_tcc_prompting_hits,
    "post_tcc_inspect_log_rc": post_tcc_log_rc,
    "post_tcc_inspect_log_timed_out": post_tcc_log_timed_out,
    "post_tcc_inspect_log_readable": post_tcc_log_readable,
}
if not ok_11:
    failures.append(
        f"11_v040_elevation_and_tcc failed: el={el_ok} tcc={tcc_ok}({tcc_code}/{tcc_detail_code}) reset={reset_ok}({reset_code}/{reset_detail_code}) post_prompts={post_tcc_prompting_hits}"
    )

# 6. Clean rollback: bootout + confirm launchctl print gone + HOST_UNAVAILABLE (exit 12)
subprocess.run(["launchctl", "bootout", f"gui/{uid_val}/{host_label}"], capture_output=True, timeout=10.0)
time.sleep(0.3)
lc_after = subprocess.run(["launchctl", "print", f"gui/{uid_val}/{host_label}"], capture_output=True, text=True, timeout=5.0)
gone_from_launchd = lc_after.returncode != 0
rb_rc, rb_data, _ = run_cli(["health", "--socket", sock_path], timeout=5.0)
rb_err = ((rb_data or {}).get("error") or {}).get("code") if isinstance(rb_data, dict) else None
ok_6 = gone_from_launchd and rb_rc == 12 and rb_err == "HOST_UNAVAILABLE"
checks["06_clean_rollback"] = {
    "passed": ok_6,
    "gone_from_launchd": gone_from_launchd,
    "rc": rb_rc,
    "error_code": rb_err,
}
if not ok_6:
    failures.append(f"06_clean_rollback failed: gone={gone_from_launchd} rc={rb_rc} err={rb_err}")

receipt = {
    "schema_version": 1,
    "round_id": time.strftime("gui-launchd-%Y%m%d-%H%M%S", time.gmtime()),
    "commit_sha": commit_sha,
    "verifier": "acceptance-gui-launchd",
    "os_version": os_version,
    "os_build": os_build,
    "signing_mode": "adhoc_dev" if allow_adhoc else "developer_id_hardened_runtime",
    "bundle_id": "com.lixiaolai.janus.host",
    "session_state": session_state or "unknown",
    "result_code": "OK" if not failures else "FAIL",
    "notes": "; ".join(failures) if failures else "all 11 gui launchd acceptance checks passed",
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
