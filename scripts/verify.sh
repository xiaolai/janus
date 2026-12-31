#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

BUILD_ARGS=()
if [[ -n "${JANUS_BUILD_PATH:-}" ]]; then
  BUILD_ARGS=(--build-path "${JANUS_BUILD_PATH}")
fi

echo "==> [1/6] Checking VERSION consistency and Info.plist lint"
plutil -lint Packaging/Info.plist >/dev/null
python3 - "${REPO_ROOT}" <<'PY'
import json
import pathlib
import plistlib
import re
import sys

root = pathlib.Path(sys.argv[1]).resolve()
version_txt = (root / "VERSION").read_text(encoding="utf-8").strip()
if not version_txt:
    print("error: root VERSION file is empty", file=sys.stderr)
    sys.exit(1)

swift_src = (root / "Sources/JanusProtocol/JanusVersion.swift").read_text(encoding="utf-8")
match = re.search(r'public\s+static\s+let\s+current\s*=\s*"([^"]+)"', swift_src)
if not match:
    print("error: could not parse JanusVersion.current", file=sys.stderr)
    sys.exit(1)
swift_ver = match.group(1)

with (root / "Packaging/Info.plist").open("rb") as fh:
    plist_data = plistlib.load(fh)
plist_ver = str(plist_data.get("CFBundleShortVersionString", ""))
bundle_ver = str(plist_data.get("CFBundleVersion", ""))
min_sys_ver = str(plist_data.get("LSMinimumSystemVersion", ""))
icon_file = str(plist_data.get("CFBundleIconFile", ""))
icon_name = str(plist_data.get("CFBundleIconName", ""))

if not (version_txt == swift_ver == plist_ver):
    print(
        f"error: VERSION drift detected (VERSION={version_txt!r}, "
        f"JanusVersion.swift={swift_ver!r}, Info.plist={plist_ver!r})",
        file=sys.stderr,
    )
    sys.exit(1)

if not bundle_ver.isdigit() or int(bundle_ver) < 4:
    print(
        f"error: expected CFBundleVersion >= 4 for v0.3.0+, got {bundle_ver!r}",
        file=sys.stderr,
    )
    sys.exit(1)

if min_sys_ver != "26.0":
    print(
        f"error: expected LSMinimumSystemVersion == '26.0', got {min_sys_ver!r}",
        file=sys.stderr,
    )
    sys.exit(1)

icon_bundle_json = root / "Packaging/Resources/JanusHost.icon/icon.json"
if (
    icon_file != "JanusHost"
    or icon_name != "JanusHost"
    or not (root / "Packaging/Resources/JanusHost.icns").is_file()
    or not icon_bundle_json.is_file()
):
    print(
        f"error: invalid icon config (CFBundleIconFile={icon_file!r}, "
        f"CFBundleIconName={icon_name!r}, "
        f"icns_exists={(root / 'Packaging/Resources/JanusHost.icns').is_file()}, "
        f"icon_json_exists={icon_bundle_json.is_file()})",
        file=sys.stderr,
    )
    sys.exit(1)

try:
    json.loads(icon_bundle_json.read_text(encoding="utf-8"))
except Exception as exc:
    print(f"error: invalid Packaging/Resources/JanusHost.icon/icon.json: {exc}", file=sys.stderr)
    sys.exit(1)

feed_url = plist_data.get("SUFeedURL")
pub_key = plist_data.get("SUPublicEDKey")
req_signed = plist_data.get("SURequireSignedFeed")
verify_before = plist_data.get("SUVerifyUpdateBeforeExtraction")

if (
    not isinstance(feed_url, str)
    or not feed_url.startswith("https://")
    or not isinstance(pub_key, str)
    or not pub_key.strip()
    or req_signed is not True
    or verify_before is not True
):
    print(
        f"error: Sparkle Info.plist security keys invalid: "
        f"SUFeedURL={feed_url!r}, SUPublicEDKey_present={bool(pub_key)}, "
        f"SURequireSignedFeed={req_signed!r}, SUVerifyUpdateBeforeExtraction={verify_before!r}",
        file=sys.stderr,
    )
    sys.exit(1)

print(f"VERSION parity OK: {version_txt} (build {bundle_ver})")
print(f"LSMinimumSystemVersion OK: {min_sys_ver}")
print("Sparkle plist check OK")
PY

echo "==> [2/6] Running swift test"
swift test ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}

if [[ "${JANUS_SKIP_MUTANTS:-0}" != "1" ]]; then
  echo "==> [3/6] Running live source mutant check"
  MUTANT_ARGS=(--repo "${REPO_ROOT}")
  if [[ -n "${JANUS_BUILD_PATH:-}" ]]; then
    MUTANT_ARGS+=(--build-path "${JANUS_BUILD_PATH}-mutants")
  fi
  PYTHONDONTWRITEBYTECODE=1 python3 "${REPO_ROOT}/scripts/mutant_check.py" "${MUTANT_ARGS[@]}"
else
  echo "==> [3/6] Skipping mutant check (JANUS_SKIP_MUTANTS=1)"
fi

echo "==> [4/6] Building release binaries"
swift build -c release ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}

echo "==> [5/6] Checking privilege-boundary linkages (otool -L) & Mach-O LC_BUILD_VERSION"
BIN_DIR="$(swift build -c release ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} --show-bin-path)"
HOST_BIN_PATH="${BIN_DIR}/JanusHostApp"
if [[ ! -x "${HOST_BIN_PATH}" ]]; then
  echo "error: expected release binary missing: ${HOST_BIN_PATH}" >&2
  exit 1
fi
python3 - "${HOST_BIN_PATH}" <<'PY'
import re
import subprocess
import sys

bin_path = sys.argv[1]
out = subprocess.check_output(["otool", "-l", bin_path], text=True)

in_build_ver = False
minos = None
sdk = None
for line in out.splitlines():
    stripped = line.strip()
    if stripped.startswith("cmd "):
        if in_build_ver:
            break
        in_build_ver = (stripped == "cmd LC_BUILD_VERSION")
        continue
    if in_build_ver:
        m_min = re.match(r"^minos\s+([0-9]+(?:\.[0-9]+)*)$", stripped)
        if m_min:
            minos = m_min.group(1)
        m_sdk = re.match(r"^sdk\s+([0-9]+(?:\.[0-9]+)*)$", stripped)
        if m_sdk:
            sdk = m_sdk.group(1)

def ver_tuple(v: str) -> tuple[int, ...]:
    parts = [int(x) for x in v.split(".")]
    while len(parts) < 2:
        parts.append(0)
    return tuple(parts)

if not minos or not sdk:
    print(f"error: missing LC_BUILD_VERSION minos/sdk in {bin_path}", file=sys.stderr)
    sys.exit(1)

if ver_tuple(minos) < (26, 0) or ver_tuple(sdk) < (26, 0):
    print(
        f"error: JanusHostApp LC_BUILD_VERSION too old: minos={minos}, sdk={sdk} (expected >= 26.0)",
        file=sys.stderr,
    )
    sys.exit(1)

print(f"JanusHostApp LC_BUILD_VERSION OK: minos={minos} sdk={sdk}")
PY
FORBIDDEN_FW_RE='/(Sparkle|AppKit|ApplicationServices|ScreenCaptureKit|OSAKit|CoreGraphics)\.framework/|libsqlite3'
for bin_name in janus janus-mcp janus-launcher; do
  bin_path="${BIN_DIR}/${bin_name}"
  if [[ ! -x "${bin_path}" ]]; then
    echo "error: expected release binary missing: ${bin_path}" >&2
    exit 1
  fi
  if otool -L "${bin_path}" | grep -E "${FORBIDDEN_FW_RE}" >/dev/null; then
    echo "error: forbidden GUI/TCC/auto-update framework linked by ${bin_path}:" >&2
    otool -L "${bin_path}" | grep -E "${FORBIDDEN_FW_RE}" >&2
    exit 1
  fi
done

echo "==> [6/6] Running static anti-escape-hatch & secret hygiene scan"
python3 - "${REPO_ROOT}" <<'PY'
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1]).resolve()
scan_dirs = [root / "Sources", root / "Packaging", root / "scripts"]

# Construct forbidden patterns dynamically so this gate contains zero literal violations.
forbidden_literals = [
    ("personal_home_path", "/Users/" + "joker"),
    ("applescript_cli", "osa" + "script"),
    ("legacy_window_capture", "CGWindowList" + "CreateImage"),
    ("legacy_display_capture", "CGDisplay" + "CreateImage"),
    ("dynamic_loader", "dl" + "open"),
    ("external_audit_tool", "fab" + "er"),
]

private_ip_re = re.compile(
    r"(?<![0-9.])("
    r"10\.\d{1,3}\.\d{1,3}\.\d{1,3}"
    r"|192\.168\.\d{1,3}\.\d{1,3}"
    r"|172\.(?:1[6-9]|2[0-9]|3[01])\.\d{1,3}\.\d{1,3}"
    r"|100\.(?:6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.\d{1,3}\.\d{1,3}"
    r")(?![0-9.])"
)

violations = []
for base in scan_dirs:
    if not base.exists():
        violations.append(f"missing expected scan directory: {base.relative_to(root)}")
        continue
    for path in sorted(base.rglob("*")):
        if not path.is_file():
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        rel = path.relative_to(root).as_posix()
        for line_no, line in enumerate(text.splitlines(), start=1):
            for tag, needle in forbidden_literals:
                if needle in line:
                    violations.append(f"{rel}:{line_no}: forbidden {tag}")
            for match in private_ip_re.finditer(line):
                violations.append(f"{rel}:{line_no}: hardcoded private IP ({match.group(1)})")

if violations:
    for item in violations:
        print(f"hygiene error: {item}", file=sys.stderr)
    sys.exit(1)

print("Static hygiene scan passed (0 violations).")
PY

echo "All verify.sh gates passed."
