#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
HOST_BUNDLE_ID="com.lixiaolai.janus.host"
LAUNCHER_LABEL="com.lixiaolai.janus.launcher"

SOCKET_ARG=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --socket)
      if [[ $# -lt 2 ]]; then
        echo "error: --socket requires a value" >&2
        exit 2
      fi
      SOCKET_ARG=(--socket "$2")
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--socket <path>]"
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      exit 2
      ;;
  esac
done

UID_VAL="$(id -u)"

echo "Stopping LaunchAgent ${HOST_BUNDLE_ID} (if loaded)"
launchctl bootout "gui/${UID_VAL}/${HOST_BUNDLE_ID}" >/dev/null 2>&1 || true

echo "Stopping LaunchAgent ${LAUNCHER_LABEL} (if loaded)"
launchctl bootout "gui/${UID_VAL}/${LAUNCHER_LABEL}" >/dev/null 2>&1 || true

echo "Stopping any leftover JanusHostApp or janus-launcher owned by current user"
pkill -u "${UID_VAL}" -x JanusHostApp >/dev/null 2>&1 || true
pkill -u "${UID_VAL}" -x janus-launcher >/dev/null 2>&1 || true
for _ in $(seq 1 30); do
  if ! pgrep -u "${UID_VAL}" -x JanusHostApp >/dev/null 2>&1 && ! pgrep -u "${UID_VAL}" -x janus-launcher >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done

echo "Resetting TCC permissions strictly for ${HOST_BUNDLE_ID}"
tccutil reset Accessibility "${HOST_BUNDLE_ID}" || true
tccutil reset ScreenCapture "${HOST_BUNDLE_ID}" || true

JANUS_BIN=""
if [[ -x "${REPO_ROOT}/dist/janus" ]]; then
  JANUS_BIN="${REPO_ROOT}/dist/janus"
elif command -v janus >/dev/null 2>&1; then
  JANUS_BIN="$(command -v janus)"
fi

if [[ -z "${JANUS_BIN}" ]]; then
  if pgrep -u "${UID_VAL}" -x JanusHostApp >/dev/null 2>&1; then
    echo "error: JanusHostApp is still running and no janus CLI binary was found" >&2
    exit 1
  fi
  echo "Rollback complete: ${HOST_BUNDLE_ID} and ${LAUNCHER_LABEL} stopped, scoped TCC reset (janus binary already removed; skipped socket probe)."
  exit 0
fi

set +e
HEALTH_OUT="$("${JANUS_BIN}" health "${SOCKET_ARG[@]}" 2>&1)"
HEALTH_RC=$?
set -e

if [[ "${HEALTH_RC}" -eq 0 ]]; then
  echo "error: janus health still succeeded after rollback: ${HEALTH_OUT}" >&2
  exit 1
fi

if ! printf '%s' "${HEALTH_OUT}" | grep -q 'HOST_UNAVAILABLE'; then
  echo "error: expected HOST_UNAVAILABLE from janus health (rc=${HEALTH_RC}), got: ${HEALTH_OUT}" >&2
  exit 1
fi

echo "Rollback complete: ${HOST_BUNDLE_ID} and ${LAUNCHER_LABEL} stopped, scoped TCC reset, health confirmed HOST_UNAVAILABLE (rc=${HEALTH_RC})."
