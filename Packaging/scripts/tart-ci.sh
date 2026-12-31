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
  if [[ -n "${WS_BASE:-}" && -d "${WS_BASE}" ]]; then
    rm -rf "${WS_BASE}"
  fi
  rm -rf "${WORK_DIR}"
}
trap cleanup_guest EXIT

SHARED_DIR="/Volumes/My Shared Files/janus"
COPYFILE_DISABLE=1 tar --no-xattrs -C "${SHARED_DIR}" -cf - JanusHost.app | tar --no-xattrs -C "${WORK_DIR}" -xf -
if [[ -d "${SHARED_DIR}/JanusTestTargetApp.app" ]]; then
  COPYFILE_DISABLE=1 tar --no-xattrs -C "${SHARED_DIR}" -cf - JanusTestTargetApp.app | tar --no-xattrs -C "${WORK_DIR}" -xf -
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
copy_bin "janus-launcher"

HOST_APP="${WORK_DIR}/JanusHost.app"
HOST_BIN="${HOST_APP}/Contents/MacOS/JanusHostApp"
CLI_BIN="${WORK_DIR}/bin/janus"
MCP_BIN="${WORK_DIR}/bin/janus-mcp"
LAUNCHER_BIN="${WORK_DIR}/bin/janus-launcher"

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

SM_LIFECYCLE_JSON="$(python3 - "${HOST_BIN}" <<'PY'
import json, subprocess, sys
host_bin = sys.argv[1]
def run_flag(flag):
    try:
        p = subprocess.run([host_bin, flag], capture_output=True, text=True, timeout=10.0)
        obj = json.loads(p.stdout.strip()) if p.stdout.strip() else {}
        status = obj.get("status")
        valid = (p.returncode < 128) and isinstance(status, str) and bool(status)
        return p.returncode, status if isinstance(status, str) else None, valid
    except Exception:
        return None, None, False
reg_rc, reg_st, reg_ok = run_flag("--register-agent")
st_rc, st_st, st_ok = run_flag("--agent-status")
unreg_rc, unreg_st, unreg_ok = run_flag("--unregister-agent")
print(json.dumps({
    "ok": bool(reg_ok and st_ok and unreg_ok),
    "register_rc": reg_rc,
    "register_status": reg_st,
    "status_after_register_rc": st_rc,
    "status_after_register": st_st,
    "unregister_rc": unreg_rc,
    "unregister_status": unreg_st,
}))
PY
)"

LAUNCHER_JSON="$(python3 - "${LAUNCHER_BIN}" "${WORK_DIR}" <<'PY'
import hashlib, json, os, subprocess, sys
launcher_bin, work_dir = sys.argv[1:3]
res = {
    "ok": False,
    "list_ok": False,
    "check_valid_ok": False,
    "check_invalid_denied_ok": False,
    "spawn_true_ok": False,
    "spawn_exit_code": None,
    "sha_mismatch_denied_ok": False,
    "sha_mismatch_error_code": None,
    "launchd_mode_rejected_ok": False,
    "launchd_mode_error_code": None,
}
try:
    if not os.path.isfile(launcher_bin) or not os.access(launcher_bin, os.X_OK):
        print(json.dumps(res))
        sys.exit(0)
    with open("/usr/bin/true", "rb") as fh:
        true_sha = hashlib.sha256(fh.read()).hexdigest()
    allowlist_path = os.path.join(work_dir, "launcher-allowlist.json")
    valid_only_path = os.path.join(work_dir, "launcher-allowlist-valid.json")
    cfg = {
        "version": 1,
        "entries": [
            {"id": "true_ok", "executablePath": "/usr/bin/true", "expectedSHA256": true_sha},
            {"id": "true_bad_sha", "executablePath": "/usr/bin/true", "expectedSHA256": "0" * 64},
        ],
    }
    valid_cfg = {
        "version": 1,
        "entries": [
            {"id": "true_ok", "executablePath": "/usr/bin/true", "expectedSHA256": true_sha},
        ],
    }
    for p, content in [(allowlist_path, cfg), (valid_only_path, valid_cfg)]:
        fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.fchmod(fd, 0o600)
            os.write(fd, json.dumps(content).encode("utf-8"))
        finally:
            os.close(fd)

    p_list = subprocess.run([launcher_bin, "list", "--allowlist", allowlist_path], capture_output=True, text=True, timeout=10.0)
    obj_list = json.loads(p_list.stdout.strip()) if p_list.stdout.strip() else {}
    entries = obj_list.get("entries") or []
    res["list_ok"] = (p_list.returncode == 0 and obj_list.get("ok") is True and len(entries) == 2)

    p_chk_ok = subprocess.run([launcher_bin, "check", "--allowlist", valid_only_path], capture_output=True, text=True, timeout=10.0)
    obj_chk_ok = json.loads(p_chk_ok.stdout.strip()) if p_chk_ok.stdout.strip() else {}
    res["check_valid_ok"] = (p_chk_ok.returncode == 0 and obj_chk_ok.get("ok") is True)

    p_chk_bad = subprocess.run([launcher_bin, "check", "--allowlist", allowlist_path], capture_output=True, text=True, timeout=10.0)
    obj_chk_bad = json.loads(p_chk_bad.stdout.strip()) if p_chk_bad.stdout.strip() else {}
    res["check_invalid_denied_ok"] = (p_chk_bad.returncode == 10 and obj_chk_bad.get("ok") is False and obj_chk_bad.get("errorCode") == "POLICY_DENIED")

    p_ok = subprocess.run([launcher_bin, "run", "--allowlist", allowlist_path, "--entry", "true_ok"], capture_output=True, text=True, timeout=10.0)
    obj_ok = json.loads(p_ok.stdout.strip()) if p_ok.stdout.strip() else {}
    res["spawn_exit_code"] = obj_ok.get("exitCode")
    res["spawn_true_ok"] = (p_ok.returncode == 0 and obj_ok.get("ok") is True and obj_ok.get("exitCode") == 0 and obj_ok.get("timedOut") is False)

    p_sha = subprocess.run([launcher_bin, "run", "--allowlist", allowlist_path, "--entry", "true_bad_sha"], capture_output=True, text=True, timeout=10.0)
    obj_sha = json.loads(p_sha.stdout.strip()) if p_sha.stdout.strip() else {}
    res["sha_mismatch_error_code"] = obj_sha.get("errorCode")
    res["sha_mismatch_denied_ok"] = (p_sha.returncode == 10 and obj_sha.get("ok") is False and obj_sha.get("errorCode") == "POLICY_DENIED" and obj_sha.get("detailCode") == "binary_sha_mismatch")

    p_ld = subprocess.run([launcher_bin, "run", "--allowlist", allowlist_path, "--entry", "true_ok", "--launchd-mode"], capture_output=True, text=True, timeout=10.0)
    obj_ld = json.loads(p_ld.stdout.strip()) if p_ld.stdout.strip() else {}
    res["launchd_mode_error_code"] = obj_ld.get("errorCode")
    res["launchd_mode_rejected_ok"] = (p_ld.returncode == 77 and obj_ld.get("ok") is False and obj_ld.get("errorCode") == "INVALID_PARENT_ATTRIBUTION" and obj_ld.get("detailCode") == "parent_not_launchd")

    res["ok"] = bool(
        res["list_ok"]
        and res["check_valid_ok"]
        and res["check_invalid_denied_ok"]
        and res["spawn_true_ok"]
        and res["sha_mismatch_denied_ok"]
        and res["launchd_mode_rejected_ok"]
    )
except Exception:
    pass
print(json.dumps(res))
PY
)"

AQUA_OK=0
if launchctl print "gui/${UID_VAL}" >/dev/null 2>&1; then
  AQUA_OK=1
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
ATTRIBUTION_JSON='{"ok":false,"valid_call_ok":false,"invalid_token_denied_ok":false,"attribution_recorded_ok":false,"raw_canary_count_in_audit":null}'
APPLE_EVENTS_JSON='{"ok":false,"result_code":null,"detail_code":null}'
WORKSPACE_JSON='{"ok":false,"round_trip_match":false,"list_ok":false,"stat_ok":false,"symlink_denied_ok":false,"sensitive_denied_ok":false,"symlink_detail_code":null}'
SYNTHETIC_INPUT_JSON='{"ok":false,"hv_vmm_present":null,"result_code":null,"detail_code":null,"bounds_denial_ok":false,"bounds_result_code":null,"bounds_detail_code":null}'
FLOCK_JSON='{"ok":false,"second_rc":null,"socket_intact":false,"primary_health_ok":false}'
CLI_ONBOARDING_JSON='{"ok":false,"help_ok":false,"allowlist_init_ok":false,"allowlist_add_ok":false,"allowlist_check_ok":false,"doctor_ok":false}'
WINDOWS_CAPTURE_JSON='{"ok":false,"windows_list_ok":false,"windows_list_code":null,"capture_out_ok":false,"capture_code":null}'
V040_JSON='{"ok":false,"version_ok":false,"health_fields_ok":false,"elevation_status_ok":false,"tcc_inspect_ok":false,"tcc_inspect_code":null,"tcc_inspect_detail_code":null,"tcc_reset_stepup_denied_ok":false,"tcc_reset_code":null,"tcc_reset_detail_code":null}'

if [[ "${AQUA_OK}" -eq 1 ]]; then
  SOCK_PATH="${WORK_DIR}/c.sock"
  if [[ ${#SOCK_PATH} -ge 104 ]]; then
    echo "error: socket path exceeds 103 bytes (${#SOCK_PATH})" >&2
    exit 1
  fi
  WS_BASE="$(mktemp -d "${TMPDIR:-/tmp}/janus-ci-ws.XXXXXX")"
  chmod 700 "${WS_BASE}"
  mkdir -p "${WS_BASE}/ws"
  chmod 700 "${WS_BASE}/ws"
  WS_ROOT="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "${WS_BASE}/ws")"
  OUTSIDE_FILE="${WORK_DIR}/outside.txt"
  printf 'janus-outside-sentinel' > "${OUTSIDE_FILE}"
  chmod 600 "${OUTSIDE_FILE}"
  ln -s "${OUTSIDE_FILE}" "${WS_ROOT}/escape.txt"

  CANARY_TOKEN="$(python3 -c 'import secrets; print(secrets.token_hex(24))')"
  ALLOWLIST_PATH="${WORK_DIR}/allowlist.json"
  AUDIT_LOG="${WORK_DIR}/audit.log"
  PLIST_PATH="${WORK_DIR}/${LABEL}.plist"

  python3 - "${ALLOWLIST_PATH}" "${WS_ROOT}" "${CANARY_TOKEN}" <<'PY'
import hashlib, json, os, sys
allowlist_path, ws_root, canary_token = sys.argv[1:4]
token_sha = hashlib.sha256(canary_token.encode("utf-8")).hexdigest()
cfg = {
    "version": 1,
    "policyVersion": "v1-tart-ci",
    "targets": [
        {
            "id": "test_window",
            "bundleIdentifier": "com.lixiaolai.janus.test-target",
            "allowedOperations": ["test_window.title", "ax.tree", "windows.list", "capture", "input.send"],
            "allowSyntheticInput": True,
        },
        {
            "id": "finder_ae",
            "bundleIdentifier": "com.apple.finder",
            "allowedOperations": ["apple_events.query"],
        },
        {
            "id": "workspace_ci",
            "bundleIdentifier": "com.lixiaolai.janus.test-target",
            "allowedOperations": ["workspace.read", "workspace.write", "workspace.list", "workspace.stat"],
            "workspaceRoots": [ws_root],
        },
    ],
    "attributionTokens": [
        {
            "tokenId": "ci-canary",
            "sha256": token_sha,
            "label": "tart-ci-canary",
        }
    ],
}
fd = os.open(allowlist_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
try:
    os.fchmod(fd, 0o600)
    os.write(fd, json.dumps(cfg).encode("utf-8"))
finally:
    os.close(fd)
PY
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

    ATTRIBUTION_JSON="$(python3 - "${CLI_BIN}" "${SOCK_PATH}" "${AUDIT_LOG}" "${CANARY_TOKEN}" <<'PY'
import json, os, subprocess, sys
cli_bin, sock_path, audit_log, canary = sys.argv[1:5]
bad_token = "invalid-canary-token-0000"
res = {
    "ok": False,
    "valid_call_ok": False,
    "invalid_token_denied_ok": False,
    "attribution_recorded_ok": False,
    "raw_canary_count_in_audit": None,
}
try:
    env_valid = os.environ.copy()
    env_valid["JANUS_CI_TOKEN"] = canary
    p1 = subprocess.run([cli_bin, "health", "--socket", sock_path, "--attribution-token-env", "JANUS_CI_TOKEN"], capture_output=True, text=True, timeout=10.0, env=env_valid)
    o1 = json.loads(p1.stdout.strip()) if p1.stdout.strip() else {}
    res["valid_call_ok"] = (p1.returncode == 0 and o1.get("ok") is True)

    env_bad = os.environ.copy()
    env_bad["JANUS_CI_TOKEN"] = bad_token
    p2 = subprocess.run([cli_bin, "health", "--socket", sock_path, "--attribution-token-env", "JANUS_CI_TOKEN"], capture_output=True, text=True, timeout=10.0, env=env_bad)
    o2 = json.loads(p2.stdout.strip()) if p2.stdout.strip() else {}
    err2 = o2.get("error") or {}
    res["invalid_token_denied_ok"] = (p2.returncode == 10 and o2.get("ok") is False and err2.get("code") == "POLICY_DENIED" and err2.get("detailCode") == "invalid_attribution_token")

    with open(audit_log, "r", encoding="utf-8") as fh:
        raw_audit = fh.read()
    raw_count = raw_audit.count(canary) + raw_audit.count(bad_token)
    res["raw_canary_count_in_audit"] = raw_count
    records = [json.loads(line) for line in raw_audit.splitlines() if line.strip()]
    has_attr = any(r.get("attributionId") == "ci-canary" and r.get("resultCode") == "OK" for r in records)
    has_denied = any(r.get("resultCode") == "POLICY_DENIED" for r in records)
    res["attribution_recorded_ok"] = bool(has_attr and has_denied)
    res["ok"] = bool(res["valid_call_ok"] and res["invalid_token_denied_ok"] and res["attribution_recorded_ok"] and raw_count == 0)
except Exception:
    pass
print(json.dumps(res))
PY
)"
    unset CANARY_TOKEN

    APPLE_EVENTS_JSON="$(python3 - "${CLI_BIN}" "${SOCK_PATH}" <<'PY'
import json, subprocess, sys
cli_bin, sock_path = sys.argv[1:3]
res = {"ok": False, "result_code": None, "detail_code": None}
try:
    p = subprocess.run([cli_bin, "call", "apple_events.query", "--target", "finder_ae", "--query-id", "running_state", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    obj = json.loads(p.stdout.strip()) if p.stdout.strip() else {}
    if p.returncode == 0 and obj.get("ok") is True:
        payload = obj.get("payload") or {}
        val = payload.get("value") or {}
        if payload.get("type") == "apple_events_query" and val.get("queryId") == "running_state":
            res["ok"] = True
            res["result_code"] = "OK"
    else:
        err = obj.get("error") or {}
        code = err.get("code")
        res["result_code"] = code
        res["detail_code"] = err.get("detailCode")
        if p.returncode == 11 and code == "PERMISSION_REQUIRED":
            res["ok"] = True
except Exception:
    pass
print(json.dumps(res))
PY
)"

    WORKSPACE_JSON="$(python3 - "${CLI_BIN}" "${SOCK_PATH}" "${WS_ROOT}" <<'PY'
import base64, hashlib, json, os, subprocess, sys
cli_bin, sock_path, ws_root = sys.argv[1:4]
res = {
    "ok": False,
    "round_trip_match": False,
    "list_ok": False,
    "stat_ok": False,
    "symlink_denied_ok": False,
    "sensitive_denied_ok": False,
    "symlink_detail_code": None,
}
try:
    probe = b"janus-phase-c-workspace-roundtrip\n"
    probe_b64 = base64.b64encode(probe).decode("ascii")
    probe_sha = hashlib.sha256(probe).hexdigest()

    pw = subprocess.run([cli_bin, "call", "workspace.write", "--target", "workspace_ci", "--root", ws_root, "--path", "probe.txt", "--content-base64", probe_b64, "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    ow = json.loads(pw.stdout.strip()) if pw.stdout.strip() else {}
    wval = (ow.get("payload") or {}).get("value") or {}
    write_ok = (pw.returncode == 0 and ow.get("ok") is True and wval.get("bytes") == len(probe) and wval.get("sha256") == probe_sha)

    pr = subprocess.run([cli_bin, "call", "workspace.read", "--target", "workspace_ci", "--root", ws_root, "--path", "probe.txt", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    or_obj = json.loads(pr.stdout.strip()) if pr.stdout.strip() else {}
    rval = (or_obj.get("payload") or {}).get("value") or {}
    decoded = base64.b64decode(rval.get("contentBase64") or "", validate=True) if rval.get("contentBase64") else b""
    read_ok = (pr.returncode == 0 and or_obj.get("ok") is True and decoded == probe and rval.get("sha256") == probe_sha)
    res["round_trip_match"] = bool(write_ok and read_ok)

    pl = subprocess.run([cli_bin, "call", "workspace.list", "--target", "workspace_ci", "--root", ws_root, "--path", ".", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    ol_obj = json.loads(pl.stdout.strip()) if pl.stdout.strip() else {}
    lval = (ol_obj.get("payload") or {}).get("value") or {}
    lnames = [e.get("name") for e in (lval.get("entries") or []) if isinstance(e, dict)]
    res["list_ok"] = (pl.returncode == 0 and ol_obj.get("ok") is True and "probe.txt" in lnames)

    pst = subprocess.run([cli_bin, "call", "workspace.stat", "--target", "workspace_ci", "--root", ws_root, "--path", "probe.txt", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    ost_obj = json.loads(pst.stdout.strip()) if pst.stdout.strip() else {}
    stval = (ost_obj.get("payload") or {}).get("value") or {}
    res["stat_ok"] = (pst.returncode == 0 and ost_obj.get("ok") is True and stval.get("isRegularFile") is True and stval.get("sha256") == probe_sha)

    ps = subprocess.run([cli_bin, "call", "workspace.read", "--target", "workspace_ci", "--root", ws_root, "--path", "escape.txt", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    os_obj = json.loads(ps.stdout.strip()) if ps.stdout.strip() else {}
    serr = os_obj.get("error") or {}
    res["symlink_detail_code"] = serr.get("detailCode")
    res["symlink_denied_ok"] = (ps.returncode == 10 and os_obj.get("ok") is False and serr.get("code") == "POLICY_DENIED" and serr.get("detailCode") == "symlink_forbidden")

    # Sensitive path denials: .env, .git, Library/Application Support/Janus
    env_file = os.path.join(ws_root, ".env")
    with open(env_file, "w", encoding="utf-8") as fh:
        fh.write("DENY_FIXTURE=1\n")
    os.makedirs(os.path.join(ws_root, ".git"), exist_ok=True)
    with open(os.path.join(ws_root, ".git", "config"), "w", encoding="utf-8") as fh:
        fh.write("[core]\n")
    os.makedirs(os.path.join(ws_root, "Library", "Application Support", "Janus"), exist_ok=True)
    with open(os.path.join(ws_root, "Library", "Application Support", "Janus", "allowlist.json"), "w", encoding="utf-8") as fh:
        fh.write("{}\n")

    sens_ok = True
    for rel_path in [".env", ".git/config", "Library/Application Support/Janus/allowlist.json"]:
        p_sens = subprocess.run([cli_bin, "call", "workspace.read", "--target", "workspace_ci", "--root", ws_root, "--path", rel_path, "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
        o_sens = json.loads(p_sens.stdout.strip()) if p_sens.stdout.strip() else {}
        e_sens = o_sens.get("error") or {}
        if not (p_sens.returncode == 10 and o_sens.get("ok") is False and e_sens.get("code") == "POLICY_DENIED" and e_sens.get("detailCode") == "sensitive_path_forbidden"):
            sens_ok = False
    res["sensitive_denied_ok"] = sens_ok

    res["ok"] = bool(res["round_trip_match"] and res["list_ok"] and res["stat_ok"] and res["symlink_denied_ok"] and res["sensitive_denied_ok"])
except Exception:
    pass
print(json.dumps(res))
PY
)"

    SYNTHETIC_INPUT_JSON="$(python3 - "${CLI_BIN}" "${SOCK_PATH}" <<'PY'
import json, subprocess, sys
cli_bin, sock_path = sys.argv[1:3]
res = {
    "ok": False,
    "hv_vmm_present": None,
    "result_code": None,
    "detail_code": None,
    "bounds_denial_ok": False,
    "bounds_result_code": None,
    "bounds_detail_code": None,
}
try:
    hv = subprocess.run(["sysctl", "-n", "kern.hv_vmm_present"], capture_output=True, text=True, timeout=5.0)
    if hv.returncode == 0 and hv.stdout.strip().isdigit():
        res["hv_vmm_present"] = int(hv.stdout.strip())
    p = subprocess.run([cli_bin, "call", "input.send", "--target", "test_window", "--action", "key", "--key-code", "56", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    obj = json.loads(p.stdout.strip()) if p.stdout.strip() else {}
    key_ok = False
    if p.returncode == 0 and obj.get("ok") is True:
        payload = obj.get("payload") or {}
        if payload.get("type") == "input_send":
            key_ok = True
            res["result_code"] = "OK"
    else:
        err = obj.get("error") or {}
        code = err.get("code")
        res["result_code"] = code
        res["detail_code"] = err.get("detailCode")
        if p.returncode == 11 and code == "PERMISSION_REQUIRED":
            key_ok = True

    pb = subprocess.run([cli_bin, "call", "input.send", "--target", "test_window", "--action", "click", "--x", "16000", "--y", "16000", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    ob = json.loads(pb.stdout.strip()) if pb.stdout.strip() else {}
    eb = ob.get("error") or {}
    bcode = eb.get("code")
    res["bounds_result_code"] = bcode
    res["bounds_detail_code"] = eb.get("detailCode")
    if pb.returncode == 10 and bcode == "POLICY_DENIED":
        res["bounds_denial_ok"] = True
    elif pb.returncode == 13 and bcode == "TARGET_UNAVAILABLE":
        res["bounds_denial_ok"] = True
    elif pb.returncode == 11 and bcode == "PERMISSION_REQUIRED":
        res["bounds_denial_ok"] = True

    res["ok"] = bool(key_ok and res["bounds_denial_ok"])
except Exception:
    pass
print(json.dumps(res))
PY
)"

    FLOCK_JSON="$(python3 - "${HOST_BIN}" "${CLI_BIN}" "${SOCK_PATH}" "${ALLOWLIST_PATH}" "${AUDIT_LOG}" <<'PY'
import json, os, stat, subprocess, sys
host_bin, cli_bin, sock_path, allowlist_path, audit_log = sys.argv[1:6]
res = {"ok": False, "second_rc": None, "socket_intact": False, "primary_health_ok": False}
try:
    p2 = subprocess.run(
        [host_bin, "--daemon-only", "--socket", sock_path, "--allowlist", allowlist_path, "--audit-log", audit_log],
        capture_output=True,
        text=True,
        timeout=10.0,
    )
    res["second_rc"] = p2.returncode
    res["socket_intact"] = os.path.exists(sock_path) and stat.S_ISSOCK(os.stat(sock_path).st_mode)
    ph = subprocess.run([cli_bin, "health", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    oh = json.loads(ph.stdout.strip()) if ph.stdout.strip() else {}
    res["primary_health_ok"] = (ph.returncode == 0 and oh.get("ok") is True)
    res["ok"] = bool(p2.returncode != 0 and res["socket_intact"] and res["primary_health_ok"])
except Exception:
    pass
print(json.dumps(res))
PY
)"

    CLI_ONBOARDING_JSON="$(python3 - "${CLI_BIN}" "${SOCK_PATH}" "${WORK_DIR}" "${ALLOWLIST_PATH}" <<'PY'
import json, os, stat, subprocess, sys
cli_bin, sock_path, work_dir, allowlist_path = sys.argv[1:5]
res = {"ok": False, "help_ok": False, "allowlist_init_ok": False, "allowlist_add_ok": False, "allowlist_check_ok": False, "doctor_ok": False}
try:
    ph = subprocess.run([cli_bin, "--help"], capture_output=True, text=True, timeout=10.0)
    res["help_ok"] = (ph.returncode == 0 and bool((ph.stdout or "").strip()))

    al_path = os.path.join(work_dir, "cli-allowlist.json")
    pi = subprocess.run([cli_bin, "allowlist", "init", "--path", al_path], capture_output=True, text=True, timeout=10.0)
    mode_ok = os.path.isfile(al_path) and ((os.stat(al_path).st_mode & 0o777) == 0o600)
    res["allowlist_init_ok"] = (pi.returncode == 0 and mode_ok)

    pa = subprocess.run([cli_bin, "allowlist", "add", "--id", "ci_added", "--bundle", "com.example.Added", "--ops", "test_window.title,workspace.read", "--path", al_path], capture_output=True, text=True, timeout=10.0)
    res["allowlist_add_ok"] = (pa.returncode == 0)

    pc = subprocess.run([cli_bin, "allowlist", "check", "--path", al_path], capture_output=True, text=True, timeout=10.0)
    oc = json.loads(pc.stdout.strip()) if pc.stdout.strip() else {}
    res["allowlist_check_ok"] = (pc.returncode == 0 and oc.get("ok") is True)

    pd = subprocess.run([cli_bin, "doctor", "--socket", sock_path, "--allowlist", allowlist_path], capture_output=True, text=True, timeout=10.0)
    od = json.loads(pd.stdout.strip()) if pd.stdout.strip() else {}
    h_val = (((od.get("health") or {}).get("payload") or {}).get("value")) or {}
    tids = h_val.get("targetIds") if isinstance(h_val, dict) else None
    res["doctor_ok"] = (pd.returncode == 0 and od.get("ok") is True and od.get("socketPresent") is True and isinstance(tids, list) and "test_window" in tids)

    res["ok"] = bool(res["help_ok"] and res["allowlist_init_ok"] and res["allowlist_add_ok"] and res["allowlist_check_ok"] and res["doctor_ok"])
except Exception:
    pass
print(json.dumps(res))
PY
)"

    WINDOWS_CAPTURE_JSON="$(python3 - "${CLI_BIN}" "${SOCK_PATH}" "${WORK_DIR}" <<'PY'
import json, os, subprocess, sys
cli_bin, sock_path, work_dir = sys.argv[1:4]
res = {"ok": False, "windows_list_ok": False, "windows_list_code": None, "capture_out_ok": False, "capture_code": None}
try:
    pw = subprocess.run([cli_bin, "call", "windows.list", "--target", "test_window", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    ow = json.loads(pw.stdout.strip()) if pw.stdout.strip() else {}
    if pw.returncode == 0 and ow.get("ok") is True:
        res["windows_list_code"] = "OK"
        res["windows_list_ok"] = ((ow.get("payload") or {}).get("type") == "windows_list")
    else:
        ew = ow.get("error") or {}
        res["windows_list_code"] = ew.get("code")
        res["windows_list_ok"] = (pw.returncode == 11 and ew.get("code") == "PERMISSION_REQUIRED")

    out_png = os.path.join(work_dir, "cap.png")
    pc = subprocess.run([cli_bin, "call", "capture", "--target", "test_window", "--out", out_png, "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    oc = json.loads(pc.stdout.strip()) if pc.stdout.strip() else {}
    if pc.returncode == 0 and oc.get("ok") is True:
        res["capture_code"] = "OK"
        has_png = False
        if os.path.isfile(out_png):
            with open(out_png, "rb") as fh:
                has_png = fh.read(8).startswith(b"\x89PNG\r\n\x1a\n")
        res["capture_out_ok"] = has_png
    else:
        ec = oc.get("error") or {}
        res["capture_code"] = ec.get("code")
        res["capture_out_ok"] = (pc.returncode in (11, 13) and ec.get("code") in ("PERMISSION_REQUIRED", "TARGET_UNAVAILABLE") and not os.path.exists(out_png))

    res["ok"] = bool(res["windows_list_ok"] and res["capture_out_ok"])
except Exception:
    pass
print(json.dumps(res))
PY
)"

    V040_JSON="$(python3 - "${CLI_BIN}" "${SOCK_PATH}" <<'PY'
import json, subprocess, sys
cli_bin, sock_path = sys.argv[1:3]
res = {
    "ok": False,
    "version_ok": False,
    "health_fields_ok": False,
    "elevation_status_ok": False,
    "tcc_inspect_ok": False,
    "tcc_inspect_code": None,
    "tcc_inspect_detail_code": None,
    "tcc_reset_stepup_denied_ok": False,
    "tcc_reset_code": None,
    "tcc_reset_detail_code": None,
}
try:
    ph = subprocess.run([cli_bin, "health", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    oh = json.loads(ph.stdout.strip()) if ph.stdout.strip() else {}
    hval = (oh.get("payload") or {}).get("value") or {}
    res["version_ok"] = (ph.returncode == 0 and hval.get("hostVersion") == "0.4.0")
    res["health_fields_ok"] = (
        isinstance(hval.get("totpEnrolled"), bool)
        and isinstance(hval.get("activeElevationLeases"), int)
    )

    pe = subprocess.run([cli_bin, "call", "elevation.status", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    oe = json.loads(pe.stdout.strip()) if pe.stdout.strip() else {}
    epayload = oe.get("payload") or {}
    eval_obj = epayload.get("value") or {}
    res["elevation_status_ok"] = (
        pe.returncode == 0
        and oe.get("ok") is True
        and epayload.get("type") == "elevation_status"
        and isinstance(eval_obj.get("totpEnrolled"), bool)
        and isinstance(eval_obj.get("lockedOut"), bool)
        and isinstance(eval_obj.get("activeLeases"), list)
    )

    pt = subprocess.run([cli_bin, "call", "tcc.inspect", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    ot = json.loads(pt.stdout.strip()) if pt.stdout.strip() else {}
    if pt.returncode == 0 and ot.get("ok") is True:
        tpayload = ot.get("payload") or {}
        tval = tpayload.get("value") or {}
        res["tcc_inspect_code"] = "OK"
        res["tcc_inspect_ok"] = (tpayload.get("type") == "tcc_inspect" and tval.get("readOnly") is True)
    else:
        et = ot.get("error") or {}
        res["tcc_inspect_code"] = et.get("code")
        res["tcc_inspect_detail_code"] = et.get("detailCode")
        res["tcc_inspect_ok"] = (
            pt.returncode == 11
            and et.get("code") == "PERMISSION_REQUIRED"
            and et.get("detailCode") == "fda_required"
        )

    pr = subprocess.run([cli_bin, "call", "tcc.reset", "--socket", sock_path], capture_output=True, text=True, timeout=10.0)
    or_obj = json.loads(pr.stdout.strip()) if pr.stdout.strip() else {}
    er = or_obj.get("error") or {}
    r_code = er.get("code")
    r_detail = er.get("detailCode")
    res["tcc_reset_code"] = r_code
    res["tcc_reset_detail_code"] = r_detail
    res["tcc_reset_stepup_denied_ok"] = (
        pr.returncode in (10, 11, 14)
        and or_obj.get("ok") is False
        and r_code in ("PERMISSION_REQUIRED", "POLICY_DENIED", "TARGET_DEGRADED")
        and r_detail != "capability_not_registered"
        and r_detail in (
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

    res["ok"] = bool(
        res["version_ok"]
        and res["health_fields_ok"]
        and res["elevation_status_ok"]
        and res["tcc_inspect_ok"]
        and res["tcc_reset_stepup_denied_ok"]
    )
except Exception:
    pass
print(json.dumps(res))
PY
)"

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
        if n <= 0 or n > 1_048_576:
            print(json.dumps({"ok": False, "note": f"invalid_length:{n}"}))
        else:
            body = b""
            while len(body) < n:
                chunk = s.recv(min(65536, n - len(body)))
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
  "${LAUNCHD_OK}" \
  "${HEALTH_OK}" \
  "${UNGRANTED_OK}" \
  "${MCP_OK}" \
  "${PEER_REJECT_JSON}" \
  "${ROLLBACK_OK}" \
  "${AUTHREQ_PROMPTS}" \
  "${TCC_LOG_RC}" \
  "${TCC_LOG_TIMED_OUT}" \
  "${BTM_JSON}" \
  "${SM_LIFECYCLE_JSON}" \
  "${ATTRIBUTION_JSON}" \
  "${APPLE_EVENTS_JSON}" \
  "${WORKSPACE_JSON}" \
  "${LAUNCHER_JSON}" \
  "${SYNTHETIC_INPUT_JSON}" \
  "${FLOCK_JSON}" \
  "${CLI_ONBOARDING_JSON}" \
  "${WINDOWS_CAPTURE_JSON}" \
  "${V040_JSON}" <<'PY'
import json, sys
(
    os_ver, os_build, kc, cs_ok, agent_raw, aqua_ok,
    lc_ok, h_ok, ug_ok, mcp_ok, peer_raw, rb_ok, prompts, tcc_rc, tcc_to, btm_raw,
    sm_raw, attr_raw, ae_raw, ws_raw, launcher_raw, input_raw,
    flock_raw, cli_onboard_raw, win_cap_raw, v040_raw
) = sys.argv[1:27]
def load_obj(raw, default):
    try:
        val = json.loads(raw)
        return val if isinstance(val, dict) else default
    except Exception:
        return default
agent_obj = load_obj(agent_raw, {})
peer_obj = load_obj(peer_raw, {"ok": False, "note": "parse_error"})
btm_obj = load_obj(btm_raw, {"lines": None, "rc": None, "timed_out": False, "janus_present": False})
sm_obj = load_obj(sm_raw, {"ok": False})
attr_obj = load_obj(attr_raw, {"ok": False})
ae_obj = load_obj(ae_raw, {"ok": False})
ws_obj = load_obj(ws_raw, {"ok": False})
launcher_obj = load_obj(launcher_raw, {"ok": False})
input_obj = load_obj(input_raw, {"ok": False})
flock_obj = load_obj(flock_raw, {"ok": False})
cli_onboard_obj = load_obj(cli_onboard_raw, {"ok": False})
win_cap_obj = load_obj(win_cap_raw, {"ok": False})
v040_obj = load_obj(v040_raw, {"ok": False})
tcc_rc_val = int(tcc_rc) if tcc_rc != "" else None
prompts_val = int(prompts) if prompts != "" else None
out = {
    "os_version": os_ver,
    "os_build": os_build,
    "keychain_state": kc,
    "codesign_strict_ok": cs_ok == "1",
    "agent_status": agent_obj.get("status"),
    "agent_supported": agent_obj.get("supported"),
    "sm_service_lifecycle": sm_obj,
    "aqua_session_present": aqua_ok == "1",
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
    "attribution_token": attr_obj,
    "apple_events_preflight": ae_obj,
    "workspace_fs": ws_obj,
    "janus_launcher": launcher_obj,
    "synthetic_input": input_obj,
    "flock_singleton": flock_obj,
    "cli_onboarding": cli_onboard_obj,
    "windows_and_capture": win_cap_obj,
    "v040_stepup_and_tcc": v040_obj,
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
    result_code = "PARTIAL_NO_AQUA" if guest.get("codesign_strict_ok") else "FAIL"
else:
    all_ok = all([
        guest.get("codesign_strict_ok"),
        guest.get("launchd_running"),
        guest.get("health_ok"),
        guest.get("ungranted_permission_required_ok"),
        guest.get("mcp_parity_ok"),
        guest.get("peer_rejected_ok"),
        guest.get("rollback_host_unavailable_ok"),
        (guest.get("sm_service_lifecycle") or {}).get("ok") is True,
        (guest.get("attribution_token") or {}).get("ok") is True,
        (guest.get("apple_events_preflight") or {}).get("ok") is True,
        (guest.get("workspace_fs") or {}).get("ok") is True,
        (guest.get("janus_launcher") or {}).get("ok") is True,
        (guest.get("synthetic_input") or {}).get("ok") is True,
        (guest.get("flock_singleton") or {}).get("ok") is True,
        (guest.get("cli_onboarding") or {}).get("ok") is True,
        (guest.get("windows_and_capture") or {}).get("ok") is True,
        (guest.get("v040_stepup_and_tcc") or {}).get("ok") is True,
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
