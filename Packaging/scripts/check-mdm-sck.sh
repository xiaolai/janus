#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PROFILE_PATH="${REPO_ROOT}/Packaging/mdm/janus-pppc-sck.mobileconfig"
STRICT=0

usage() {
  cat <<'USAGE'
Usage: check-mdm-sck.sh [--profile <path>] [--strict]
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)
      [[ $# -ge 2 ]] || { echo "error: --profile requires a value" >&2; exit 2; }
      PROFILE_PATH="$2"
      shift 2
      ;;
    --strict)
      STRICT=1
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

TEMPLATE_VALID=0
if [[ -f "${PROFILE_PATH}" ]] && plutil -lint "${PROFILE_PATH}" >/dev/null 2>&1; then
  TEMPLATE_VALID=1
fi

OS_VERSION="$(sw_vers -productVersion 2>/dev/null || echo "unknown")"

ENROLL_RAW="$(profiles status -type enrollment 2>&1 || true)"
PROFILES_XML="$(profiles show -output stdout-xml 2>/dev/null || true)"

JSON_OUT="$(python3 - "${TEMPLATE_VALID}" "${OS_VERSION}" "${ENROLL_RAW}" "${PROFILES_XML}" <<'PY'
import json
import plistlib
import re
import sys

template_valid = sys.argv[1] == "1"
os_version = sys.argv[2].strip()
enroll_raw = sys.argv[3]
profiles_xml = sys.argv[4]


def parse_version_tuple(raw):
    parts = re.findall(r"\d+", raw)
    if not parts:
        return ()
    return tuple(int(p) for p in parts[:3])


ver = parse_version_tuple(os_version)
os_supports_sck_bypass = bool(ver) and ((ver[0], ver[1] if len(ver) > 1 else 0) >= (15, 1))

mdm_enrolled = None
m = re.search(r"MDM enrollment:\s*(Yes|No)", enroll_raw, flags=re.IGNORECASE)
if m:
    mdm_enrolled = m.group(1).lower() == "yes"

pppc_installed = None
sck_bypass_installed = None
xml_stripped = profiles_xml.strip()
if xml_stripped.startswith("<?xml") or xml_stripped.startswith("<plist"):
    try:
        parsed = plistlib.loads(profiles_xml.encode("utf-8"))
        pppc_installed = False
        sck_bypass_installed = False

        def walk(node):
            global pppc_installed, sck_bypass_installed
            if isinstance(node, dict):
                if node.get("PayloadType") == "com.apple.TCC.configuration-profile-policy":
                    services = node.get("Services")
                    if isinstance(services, dict):
                        entries = services.get("Accessibility")
                        if isinstance(entries, list):
                            for entry in entries:
                                if (
                                    isinstance(entry, dict)
                                    and entry.get("Identifier") == "com.lixiaolai.janus.host"
                                    and entry.get("Allowed") is True
                                ):
                                    pppc_installed = True
                if (
                    node.get("PayloadType") == "com.apple.applicationaccess"
                    and node.get("forceBypassScreenCaptureAlert") is True
                ):
                    sck_bypass_installed = True
                for val in node.values():
                    walk(val)
            elif isinstance(node, list):
                for item in node:
                    walk(item)

        walk(parsed)
    except Exception:
        pppc_installed = None
        sck_bypass_installed = None

remediation = []
if not template_valid:
    status = "template_invalid"
    remediation.append("Fix Packaging/mdm/janus-pppc-sck.mobileconfig so plutil -lint passes.")
elif not os_supports_sck_bypass:
    status = "os_unsupported"
    remediation.append("Upgrade host to macOS 15.1 or newer for forceBypassScreenCaptureAlert support.")
elif pppc_installed is True and sck_bypass_installed is True and mdm_enrolled is True:
    status = "compliant"
elif pppc_installed is False or sck_bypass_installed is False or mdm_enrolled is False:
    status = "profile_missing"
    if mdm_enrolled is False:
        remediation.append("Enroll host in supervised MDM before deploying the signed mobileconfig profile.")
    if pppc_installed is False:
        remediation.append("Deploy Accessibility PPPC policy allowing com.lixiaolai.janus.host via MDM.")
    if sck_bypass_installed is False:
        remediation.append("Replace <TEAM_ID>/<UUID-*> placeholders and deploy janus-pppc-sck.mobileconfig via MDM.")
else:
    status = "enrollment_or_profile_unverified"
    remediation.append("Run with MDM profile inspection access to verify MDM enrollment, com.lixiaolai.janus.host PPPC, and forceBypassScreenCaptureAlert.")

receipt = {
    "template_valid": template_valid,
    "os_version": os_version,
    "os_supports_sck_bypass": os_supports_sck_bypass,
    "mdm_enrolled": mdm_enrolled,
    "pppc_profile_installed": pppc_installed,
    "sck_bypass_profile_installed": sck_bypass_installed,
    "status": status,
    "remediation": " ".join(remediation) if remediation else "none",
}
print(json.dumps(receipt, indent=2))
PY
)"

printf '%s\n' "${JSON_OUT}"

if [[ "${TEMPLATE_VALID}" -ne 1 ]]; then
  exit 1
fi
if [[ "${STRICT}" -eq 1 ]]; then
  STATUS="$(printf '%s' "${JSON_OUT}" | python3 -c 'import json, sys; print(json.load(sys.stdin)["status"])')"
  if [[ "${STATUS}" != "compliant" ]]; then
    exit 1
  fi
fi
exit 0
