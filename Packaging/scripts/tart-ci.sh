#!/usr/bin/env bash
set -euo pipefail

BASE_VM="legio-golden-macos27"
DIST_DIR="dist"
OUT_RECEIPT=""
VM_USER=""
COMMIT_SHA=""

usage() {
  cat <<'USAGE'
Usage: tart-ci.sh [--base-vm <name>] [--dist <path>] [--output <receipt.json>] [--commit-sha <sha>] [--user <vm_user>]
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --base-vm)
      [[ $# -ge 2 ]] || { echo "error: --base-vm requires a value" >&2; exit 2; }
      BASE_VM="$2"
      shift 2
      ;;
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
    --user)
      [[ $# -ge 2 ]] || { echo "error: --user requires a value" >&2; exit 2; }
      VM_USER="$2"
      shift 2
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

if ! command -v tart >/dev/null 2>&1; then
  echo "error: tart CLI not found in PATH" >&2
  exit 1
fi
if [[ ! -d "${DIST_DIR}" ]]; then
  echo "error: dist directory not found: ${DIST_DIR}" >&2
  exit 1
fi
DIST_ABS="$(cd "${DIST_DIR}" && pwd)"

TS="$(date -u +%Y%m%d%H%M%S)"
VM_NAME="janus-ci-${TS}-$$"
TART_PID=""
VM_CLONED=0
GUEST_JSON=""
CI_EXIT=0

cleanup() {
  set +e
  if [[ -n "${GUEST_SCRIPT_FILE:-}" && -f "${GUEST_SCRIPT_FILE}" ]]; then
    rm -f "${GUEST_SCRIPT_FILE}"
  fi
  if [[ "${VM_CLONED}" -eq 1 ]]; then
    tart stop "${VM_NAME}" >/dev/null 2>&1 || true
    if [[ -n "${TART_PID}" ]]; then
      wait "${TART_PID}" >/dev/null 2>&1 || true
    fi
    tart delete "${VM_NAME}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

tart clone "${BASE_VM}" "${VM_NAME}" >/dev/null
VM_CLONED=1

tart run --no-graphics --dir="janus:${DIST_ABS}:ro" "${VM_NAME}" >/dev/null 2>&1 &
TART_PID=$!

READY=0
for _ in $(seq 1 120); do
  if ! kill -0 "${TART_PID}" >/dev/null 2>&1; then
    echo "error: tart run exited prematurely before guest became reachable" >&2
    exit 1
  fi
  if tart exec "${VM_NAME}" true >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 1
done

if [[ "${READY}" -ne 1 ]]; then
  echo "error: timed out waiting 120s for guest agent in disposable VM" >&2
  exit 1
fi

if [[ -z "${COMMIT_SHA}" ]]; then
  COMMIT_SHA="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
fi

KC_FILE_PATH=""
if [[ -n "${JANUS_VM_KEYCHAIN_PASS:-}" ]]; then
  KC_WRITER='import os, sys, tempfile
base = os.path.join(os.path.expanduser("~"), "Library", "Application Support", "Janus")
os.makedirs(base, mode=0o700, exist_ok=True)
os.chmod(base, 0o700)
fd, path = tempfile.mkstemp(prefix=".kc.", dir=base)
try:
    os.fchmod(fd, 0o600)
    data = sys.stdin.buffer.read()
    os.write(fd, data)
finally:
    os.close(fd)
print(path)'
  if [[ -n "${VM_USER}" ]]; then
    KC_FILE_PATH="$(printf '%s' "${JANUS_VM_KEYCHAIN_PASS}" | tart exec -i "${VM_NAME}" sudo -H -u "${VM_USER}" python3 -c "${KC_WRITER}")"
  else
    KC_FILE_PATH="$(printf '%s' "${JANUS_VM_KEYCHAIN_PASS}" | tart exec -i "${VM_NAME}" python3 -c "${KC_WRITER}")"
  fi
fi

GUEST_SCRIPT_FILE="$(mktemp "${TMPDIR:-/tmp}/janus-tart-guest.XXXXXX")"
cat > "${GUEST_SCRIPT_FILE}" <<'GUEST_SCRIPT'
set -euo pipefail
KC_FILE="${1:-}"
KEYCHAIN_PASS=""
if [[ -n "${KC_FILE}" && -f "${KC_FILE}" ]]; then
  KEYCHAIN_PASS="$(cat "${KC_FILE}")"
  rm -f "${KC_FILE}"
fi

STAGE_BASE="${HOME}/Library/Application Support/Janus"
mkdir -p "${STAGE_BASE}"
chmod 700 "${STAGE_BASE}"
WORK_DIR="$(mktemp -d "${STAGE_BASE}/ci.XXXXXX")"
chmod 700 "${WORK_DIR}"
UID_VAL="$(id -u)"
LABEL="com.lixiaolai.janus.host.ci.$$"
LOADED=0
cleanup_guest() {
  set +e
  if [[ -n "${KC_FILE:-}" && -f "${KC_FILE}" ]]; then
    rm -f "${KC_FILE}"
  fi
  if [[ "${LOADED}" -eq 1 ]]; then
    launchctl bootout "gui/${UID_VAL}/${LABEL}" >/dev/null 2>&1 || true
  fi
  rm -rf "${WORK_DIR}"
}
trap cleanup_guest EXIT

SHARED_DIR="/Volumes/My Shared Files/janus"
cp -R "${SHARED_DIR}/JanusHost.app" "${WORK_DIR}/JanusHost.app"
if [[ -d "${SHARED_DIR}/JanusTestTargetApp.app" ]]; then
  cp -R "${SHARED_DIR}/JanusTestTargetApp.app" "${WORK_DIR}/JanusTestTargetApp.app"
fi
mkdir -p "${WORK_DIR}/bin"
chmod 700 "${WORK_DIR}/bin"

copy_bin() {
  local name="$1"
  if [[ -x "${SHARED_DIR}/${name}" ]]; then
    cp -f "${SHARED_DIR}/${name}" "${WORK_DIR}/bin/${name}"
  elif [[ -x "${SHARED_DIR}/bin/${name}" ]]; then
    cp -f "${SHARED_DIR}/bin/${name}" "${WORK_DIR}/bin/${name}"
  fi
  if [[ -f "${WORK_DIR}/bin/${name}" ]]; then
    chmod 755 "${WORK_DIR}/bin/${name}"
  fi
}
copy_bin "janus"
copy_bin "janus-mcp"
copy_bin "janus-vm-guest"

HOST_APP="${WORK_DIR}/JanusHost.app"
HOST_BIN="${HOST_APP}/Contents/MacOS/JanusHostApp"
CLI_BIN="${WORK_DIR}/bin/janus"
MCP_BIN="${WORK_DIR}/bin/janus-mcp"
GUEST_BIN="${WORK_DIR}/bin/janus-vm-guest"

KEYCHAIN_STATE="unknown"
if security show-keychain-info "${HOME}/Library/Keychains/login.keychain-db" >/dev/null 2>&1; then
  KEYCHAIN_STATE="unlocked"
elif [[ -n "${KEYCHAIN_PASS}" ]]; then
  if security unlock-keychain -p "${KEYCHAIN_PASS}" "${HOME}/Library/Keychains/login.keychain-db" >/dev/null 2>&1; then
    KEYCHAIN_STATE="unlocked_by_env"
  else
    KEYCHAIN_STATE="unlock_failed"
  fi
else
  KEYCHAIN_STATE="locked"
fi
unset KEYCHAIN_PASS

tccutil reset All com.lixiaolai.janus.host >/dev/null 2>&1 || true

CODESIGN_OK=0
if codesign --verify --deep --strict "${HOST_APP}" >/dev/null 2>&1; then
  CODESIGN_OK=1
fi

AGENT_STATUS_RAW="$("${HOST_BIN}" --agent-status 2>/dev/null || echo '{}')"
OS_VERSION="$(sw_vers -productVersion 2>/dev/null || echo unknown)"
OS_BUILD="$(sw_vers -buildVersion 2>/dev/null || echo unknown)"

AQUA_OK=0
if launchctl print "gui/${UID_VAL}" >/dev/null 2>&1; then
  AQUA_OK=1
fi

GUEST_SMOKE_OK=0
GUEST_PROTO_VER=0
if [[ -x "${GUEST_BIN}" ]]; then
  SMOKE_OUT="$(python3 - "${GUEST_BIN}" <<'PY'
import json, subprocess, sys
p = subprocess.Popen([sys.argv[1], "--serve", "--stdio"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
for r in (
    {"jsonrpc": "2.0", "id": 1, "method": "ping"},
    {"jsonrpc": "2.0", "id": 2, "method": "health"},
    {"jsonrpc": "2.0", "id": 3, "method": "shutdown"},
):
    p.stdin.write(json.dumps(r) + "\n")
p.stdin.flush()
p.stdin.close()
lines = [json.loads(ln) for ln in p.stdout.read().splitlines() if ln.strip()]
p.wait(timeout=5)
ok = (
    len(lines) == 3
    and (lines[0].get("result") or {}).get("ok") is True
    and (lines[1].get("result") or {}).get("protocolVersion") == 3
    and (lines[2].get("result") or {}).get("shuttingDown") is True
)
ver = (lines[1].get("result") or {}).get("protocolVersion") if len(lines) >= 2 else 0
print(f"{1 if ok else 0} {ver}")
PY
)"
  GUEST_SMOKE_OK="${SMOKE_OUT%% *}"
  GUEST_PROTO_VER="${SMOKE_OUT##* }"
fi

LAUNCHD_OK=0
HEALTH_OK=0
UNGRANTED_OK=0
MCP_OK=0
PEER_REJECT_JSON='{"ok":false,"note":"not_run"}'
ROLLBACK_OK=0
TCC_LOG_RC=""
TCC_LOG_TIMED_OUT="false"
AUTHREQ_PROMPTS=""
BTM_JSON='{"lines":null,"rc":null,"timed_out":false,"janus_present":false}'

if [[ "${AQUA_OK}" -eq 1 ]]; then
  SOCK_PATH="${WORK_DIR}/c.sock"
  if [[ ${#SOCK_PATH} -ge 104 ]]; then
    echo "error: socket path exceeds 103 bytes (${#SOCK_PATH})" >&2
    exit 1
  fi
  ALLOWLIST_PATH="${WORK_DIR}/allowlist.json"
  AUDIT_LOG="${WORK_DIR}/audit.log"
  PLIST_PATH="${WORK_DIR}/${LABEL}.plist"

  cat > "${ALLOWLIST_PATH}" <<'JSON'
{
  "version": 1,
  "policyVersion": "v1-tart-ci",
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

  python3 - "${PLIST_PATH}" "${LABEL}" "${HOST_BIN}" "${SOCK_PATH}" "${ALLOWLIST_PATH}" "${AUDIT_LOG}" <<'PY'
import pathlib, plistlib, sys
dst, label, host_bin, sock_path, allowlist_path, audit_log = sys.argv[1:7]
plist = {
    "Label": label,
    "ProgramArguments": [host_bin, "--daemon-only", "--socket", sock_path, "--allowlist", allowlist_path, "--audit-log", audit_log],
    "LimitLoadToSessionType": "Aqua",
    "ProcessType": "Interactive",
    "KeepAlive": {"SuccessfulExit": False},
    "RunAtLoad": True,
    "Umask": 63,
}
with pathlib.Path(dst).open("wb") as fh:
    plistlib.dump(plist, fh, sort_keys=True)
PY
  plutil -lint "${PLIST_PATH}" >/dev/null
  if launchctl bootstrap "gui/${UID_VAL}" "${PLIST_PATH}" >/dev/null 2>&1; then
    LOADED=1
    for _ in $(seq 1 50); do
      if [[ -S "${SOCK_PATH}" ]] && "${CLI_BIN}" health --socket "${SOCK_PATH}" >/dev/null 2>&1; then
        HEALTH_OK=1
        break
      fi
      sleep 0.1
    done
    if launchctl print "gui/${UID_VAL}/${LABEL}" 2>/dev/null | grep -q "state = running"; then
      LAUNCHD_OK=1
    fi
  fi

  BTM_JSON="$(python3 - <<'PY'
import json, subprocess
res = {"lines": None, "rc": None, "timed_out": False, "janus_present": False}
try:
    p = subprocess.run(["sfltool", "dumpbtm"], capture_output=True, text=True, timeout=10.0)
    res["rc"] = p.returncode
    if p.returncode == 0:
        lines = p.stdout.splitlines()
        res["lines"] = len(lines)
        res["janus_present"] = any("com.lixiaolai.janus.host" in line for line in lines)
except subprocess.TimeoutExpired:
    res["timed_out"] = True
except Exception:
    pass
print(json.dumps(res))
PY
)"
  if [[ "${HEALTH_OK}" -eq 1 ]]; then
    set +e
    CALL_OUT="$("${CLI_BIN}" call test_window.title --target test_window --socket "${SOCK_PATH}" 2>/dev/null)"
    CALL_RC=$?
    set -e

    TCC_JSON="$(python3 - <<'PY'
import json, subprocess
res = {"rc": None, "timed_out": False, "prompts": None}
try:
    p = subprocess.run(
        ["/usr/bin/log", "show", "--last", "2m", "--style", "compact", "--predicate", 'subsystem == "com.apple.TCC" || subsystem == "com.apple.backgroundtaskmanagement"'],
        capture_output=True,
        text=True,
        timeout=15.0,
    )
    res["rc"] = p.returncode
    if p.returncode == 0:
        res["prompts"] = sum(
            1
            for line in p.stdout.splitlines()
            if "AUTHREQ_PROMPTING" in line
            and ("com.lixiaolai.janus.host" in line or "JanusHostApp" in line)
        )
except subprocess.TimeoutExpired:
    res["timed_out"] = True
except Exception:
    pass
print(json.dumps(res))
PY
)"
    TCC_LOG_RC="$(printf '%s' "${TCC_JSON}" | python3 -c 'import json, sys; v=json.load(sys.stdin)["rc"]; print("" if v is None else v)')"
    TCC_LOG_TIMED_OUT="$(printf '%s' "${TCC_JSON}" | python3 -c 'import json, sys; print("true" if json.load(sys.stdin)["timed_out"] else "false")')"
    AUTHREQ_PROMPTS="$(printf '%s' "${TCC_JSON}" | python3 -c 'import json, sys; v=json.load(sys.stdin)["prompts"]; print("" if v is None else v)')"

    if [[ "${CALL_RC}" -eq 11 ]] && printf '%s' "${CALL_OUT}" | grep -q "PERMISSION_REQUIRED" && [[ "${TCC_LOG_RC}" == "0" ]] && [[ "${AUTHREQ_PROMPTS}" == "0" ]]; then
      UNGRANTED_OK=1
    fi

    MCP_RES="$(python3 - "${MCP_BIN}" "${SOCK_PATH}" <<'PY'
import json, os, subprocess, sys
env = os.environ.copy()
env["JANUS_SOCKET_PATH"] = sys.argv[2]
p = subprocess.Popen([sys.argv[1], "--socket", sys.argv[2]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
def rpc(rid, method, params=None):
    m = {"jsonrpc": "2.0", "method": method}
    if rid is not None: m["id"] = rid
    if params is not None: m["params"] = params
    p.stdin.write(json.dumps(m) + "\n")
    p.stdin.flush()
    if rid is None: return None
    return json.loads(p.stdout.readline())
init = rpc(1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "tart-ci", "version": "0.1.0"}})
rpc(None, "notifications/initialized")
lst = rpc(2, "tools/list")
cal = rpc(3, "tools/call", {"name": "health", "arguments": {}})
p.stdin.close()
p.wait(timeout=5)
tools = (lst.get("result") or {}).get("tools") or []
ok = "result" in init and len(tools) >= 2 and (cal.get("result") or {}).get("isError") is False
print(1 if ok else 0)
PY
)"
    MCP_OK="${MCP_RES}"

    PEER_REJECT_JSON="$(python3 - "${SOCK_PATH}" <<'PY'
import json, socket, struct, sys
s = None
try:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(3.0)
    s.connect(sys.argv[1])
    payload = json.dumps({"version": 1, "requestId": "ci-unauth", "operation": "health", "deadlineMs": 2000}).encode("utf-8")
    s.sendall(struct.pack(">I", len(payload)) + payload)
    hdr = b""
    while len(hdr) < 4:
        chunk = s.recv(4 - len(hdr))
        if not chunk:
            break
        hdr += chunk
    if len(hdr) < 4:
        print(json.dumps({"ok": False, "note": "short_header"}))
    else:
        n = struct.unpack(">I", hdr)[0]
        body = b""
        while len(body) < n:
            chunk = s.recv(n - len(body))
            if not chunk:
                break
            body += chunk
        if len(body) < n:
            print(json.dumps({"ok": False, "note": "short_body"}))
        else:
            parsed = json.loads(body.decode("utf-8"))
            err = (parsed.get("error") or {}).get("code")
            if err == "PEER_REJECTED":
                print(json.dumps({"ok": True, "note": "PEER_REJECTED"}))
            else:
                print(json.dumps({"ok": False, "note": f"unexpected_error:{err}"}))
except Exception as exc:
    print(json.dumps({"ok": False, "note": f"exception:{type(exc).__name__}"}))
finally:
    if s is not None:
        try:
            s.close()
        except Exception:
            pass
PY
)"
  fi

  if [[ "${LOADED}" -eq 1 ]]; then
    launchctl bootout "gui/${UID_VAL}/${LABEL}" >/dev/null 2>&1 || true
    LOADED=0
    sleep 0.3
  fi
  set +e
  RB_OUT="$("${CLI_BIN}" health --socket "${SOCK_PATH}" 2>/dev/null)"
  RB_RC=$?
  set -e
  if [[ "${RB_RC}" -eq 12 ]] && printf '%s' "${RB_OUT}" | grep -q "HOST_UNAVAILABLE"; then
    ROLLBACK_OK=1
  fi
fi

python3 - \
  "${OS_VERSION}" \
  "${OS_BUILD}" \
  "${KEYCHAIN_STATE}" \
  "${CODESIGN_OK}" \
  "${AGENT_STATUS_RAW}" \
  "${AQUA_OK}" \
  "${GUEST_SMOKE_OK}" \
  "${GUEST_PROTO_VER}" \
  "${LAUNCHD_OK}" \
  "${HEALTH_OK}" \
  "${UNGRANTED_OK}" \
  "${MCP_OK}" \
  "${PEER_REJECT_JSON}" \
  "${ROLLBACK_OK}" \
  "${AUTHREQ_PROMPTS}" \
  "${TCC_LOG_RC}" \
  "${TCC_LOG_TIMED_OUT}" \
  "${BTM_JSON}" <<'PY'
import json, sys
(
    os_ver, os_build, kc, cs_ok, agent_raw, aqua_ok, g_ok, g_ver,
    lc_ok, h_ok, ug_ok, mcp_ok, peer_raw, rb_ok, prompts, tcc_rc, tcc_to, btm_raw
) = sys.argv[1:19]
try:
    agent_obj = json.loads(agent_raw)
except Exception:
    agent_obj = {}
try:
    peer_obj = json.loads(peer_raw)
except Exception:
    peer_obj = {"ok": False, "note": "parse_error"}
try:
    btm_obj = json.loads(btm_raw)
except Exception:
    btm_obj = {"lines": None, "rc": None, "timed_out": False, "janus_present": False}
tcc_rc_val = int(tcc_rc) if tcc_rc != "" else None
prompts_val = int(prompts) if prompts != "" else None
out = {
    "os_version": os_ver,
    "os_build": os_build,
    "keychain_state": kc,
    "codesign_strict_ok": cs_ok == "1",
    "agent_status": agent_obj.get("status"),
    "agent_supported": agent_obj.get("supported"),
    "aqua_session_present": aqua_ok == "1",
    "vm_guest_stdio_ok": g_ok == "1",
    "vm_guest_protocol_version": int(g_ver),
    "gui_launchd_checks": "executed" if aqua_ok == "1" else "skipped_no_aqua_session",
    "launchd_running": lc_ok == "1",
    "health_ok": h_ok == "1",
    "ungranted_permission_required_ok": ug_ok == "1",
    "authreq_prompting_count": prompts_val,
    "tcc_log_rc": tcc_rc_val,
    "tcc_log_timed_out": tcc_to == "true",
    "tcc_log_readable": tcc_rc_val == 0 and prompts_val is not None,
    "btm_lines": btm_obj.get("lines"),
    "btm_rc": btm_obj.get("rc"),
    "btm_timed_out": bool(btm_obj.get("timed_out")),
    "btm_janus_present": bool(btm_obj.get("janus_present")),
    "mcp_parity_ok": mcp_ok == "1",
    "peer_rejected_ok": peer_obj.get("ok") is True,
    "peer_note": peer_obj.get("note"),
    "rollback_host_unavailable_ok": rb_ok == "1",
}
print(json.dumps(out))
PY
GUEST_SCRIPT

set +e
if [[ -n "${VM_USER}" ]]; then
  GUEST_JSON="$(tart exec -i "${VM_NAME}" sudo -H -u "${VM_USER}" bash -s -- "${KC_FILE_PATH}" < "${GUEST_SCRIPT_FILE}")"
else
  GUEST_JSON="$(tart exec -i "${VM_NAME}" bash -s -- "${KC_FILE_PATH}" < "${GUEST_SCRIPT_FILE}")"
fi
CI_EXIT=$?
set -e
rm -f "${GUEST_SCRIPT_FILE}"
GUEST_SCRIPT_FILE=""

# Stop and delete VM now so receipt verifies tart list no longer contains it.
tart stop "${VM_NAME}" >/dev/null 2>&1 || true
wait "${TART_PID}" >/dev/null 2>&1 || true
TART_PID=""
tart delete "${VM_NAME}" >/dev/null 2>&1 || true
VM_CLONED=0

VM_DELETED=1
if tart list 2>/dev/null | awk '{print $2}' | grep -Fxq "${VM_NAME}"; then
  VM_DELETED=0
fi

FINAL_JSON="$(python3 - "${COMMIT_SHA}" "${CI_EXIT}" "${VM_DELETED}" "${GUEST_JSON}" <<'PY'
import json, sys, time

commit_sha = sys.argv[1]
ci_exit = int(sys.argv[2])
vm_deleted = sys.argv[3] == "1"
raw_guest = sys.argv[4].strip()

guest = {}
if raw_guest:
    for line in reversed(raw_guest.splitlines()):
        line = line.strip()
        if line.startswith("{"):
            try:
                guest = json.loads(line)
                break
            except json.JSONDecodeError:
                continue

if ci_exit != 0 or not guest or not vm_deleted:
    result_code = "FAIL"
elif not guest.get("aqua_session_present"):
    result_code = "PARTIAL_NO_AQUA" if (guest.get("codesign_strict_ok") and guest.get("vm_guest_stdio_ok")) else "FAIL"
else:
    all_ok = all([
        guest.get("codesign_strict_ok"),
        guest.get("vm_guest_stdio_ok"),
        guest.get("launchd_running"),
        guest.get("health_ok"),
        guest.get("ungranted_permission_required_ok"),
        guest.get("mcp_parity_ok"),
        guest.get("peer_rejected_ok"),
        guest.get("rollback_host_unavailable_ok"),
    ])
    result_code = "OK" if all_ok else "FAIL"

receipt = {
    "schema_version": 1,
    "round_id": time.strftime("tart-ci-%Y%m%d-%H%M%S", time.gmtime()),
    "commit_sha": commit_sha,
    "verifier": "tart-ci",
    "vm_deleted": vm_deleted,
    "guest_exit_code": ci_exit,
    "result_code": result_code,
    "guest": guest,
}
print(json.dumps(receipt, indent=2))
PY
)"

if [[ -n "${OUT_RECEIPT}" ]]; then
  mkdir -p "$(dirname "${OUT_RECEIPT}")"
  printf '%s\n' "${FINAL_JSON}" > "${OUT_RECEIPT}"
fi
printf '%s\n' "${FINAL_JSON}"

RESULT_CODE="$(printf '%s' "${FINAL_JSON}" | python3 -c 'import json, sys; print(json.load(sys.stdin)["result_code"])')"
if [[ "${RESULT_CODE}" == "FAIL" ]]; then
  exit 1
fi
exit 0
