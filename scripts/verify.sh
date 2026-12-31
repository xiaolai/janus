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

if not (version_txt == swift_ver == plist_ver):
    print(
        f"error: VERSION drift detected (VERSION={version_txt!r}, "
        f"JanusVersion.swift={swift_ver!r}, Info.plist={plist_ver!r})",
        file=sys.stderr,
    )
    sys.exit(1)

print(f"VERSION parity OK: {version_txt}")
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

echo "==> [5/6] Checking privilege-boundary linkages (otool -L)"
BIN_DIR="$(swift build -c release ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} --show-bin-path)"
FORBIDDEN_FW_RE='/(Sparkle|AppKit|ApplicationServices|ScreenCaptureKit)\.framework/'
for bin_name in janus janus-mcp janus-launcher; do
  bin_path="${BIN_DIR}/${bin_name}"
  if [[ ! -x "${bin_path}" ]]; then
    echo "error: expected release binary missing: ${bin_path}" >&2
    exit 1
  fi
  if otool -L "${bin_path}" | grep -E "${FORBIDDEN_FW_RE}" >/dev/null; then
    echo "error: forbidden UI/TCC framework linked by ${bin_path}:" >&2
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
