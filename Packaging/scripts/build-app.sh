#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
cd "${REPO_ROOT}"

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
  export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

NOTARIZE_PROFILE=""
DMG_OUTPUT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --notarize)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "error: --notarize requires a keychain profile name" >&2
        exit 1
      fi
      NOTARIZE_PROFILE="$2"
      shift 2
      ;;
    --dmg)
      if [[ $# -lt 2 || -z "$2" ]]; then
        echo "error: --dmg requires an output path" >&2
        exit 1
      fi
      DMG_OUTPUT="$2"
      shift 2
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      echo "usage: $0 [--notarize <profile>] [--dmg <output.dmg>]" >&2
      exit 1
      ;;
  esac
done

WORK_TMP=""
cleanup() {
  if [[ -n "${WORK_TMP}" && -d "${WORK_TMP}" ]]; then
    rm -rf "${WORK_TMP}"
  fi
}
trap cleanup EXIT

DIST_DIR="${REPO_ROOT}/dist"
VERSION_FILE="${REPO_ROOT}/VERSION"
ENTITLEMENTS="${REPO_ROOT}/Packaging/JanusHost.entitlements"
HOST_PLIST="${REPO_ROOT}/Packaging/Info.plist"
HOST_ICON="${REPO_ROOT}/Packaging/Resources/JanusHost.icns"
HOST_ICON_BUNDLE="${REPO_ROOT}/Packaging/Resources/JanusHost.icon"
HOST_LAUNCHAGENT_PLIST="${REPO_ROOT}/Packaging/launchd/com.lixiaolai.janus.host.plist"

if [[ ! -f "${VERSION_FILE}" ]]; then
  echo "error: missing ${VERSION_FILE}" >&2
  exit 1
fi
JANUS_VERSION="$(tr -d '[:space:]' < "${VERSION_FILE}")"
if [[ -z "${JANUS_VERSION}" ]]; then
  echo "error: empty version in ${VERSION_FILE}" >&2
  exit 1
fi

for required in "${HOST_PLIST}" "${HOST_ICON}" "${HOST_ICON_BUNDLE}/icon.json" "${ENTITLEMENTS}" "${HOST_LAUNCHAGENT_PLIST}"; do
  if [[ ! -f "${required}" ]]; then
    echo "error: missing ${required}" >&2
    exit 1
  fi
done

BUILD_VERSION="$(python3 - "${HOST_PLIST}" <<'PY'
import pathlib
import plistlib
import sys

with pathlib.Path(sys.argv[1]).open("rb") as fh:
    data = plistlib.load(fh)
print(data.get("CFBundleVersion", "1"))
PY
)"

SIGN_IDENTITY="${JANUS_SIGN_IDENTITY:-}"
SIGN_MODE="explicit"
if [[ -z "${SIGN_IDENTITY}" ]]; then
  SIGN_IDENTITY="$(
    security find-identity -v -p codesigning 2>/dev/null \
      | awk '/"Developer ID Application:/ { print $2; exit }' || true
  )"
  if [[ -n "${SIGN_IDENTITY}" ]]; then
    SIGN_MODE="developer_id_auto"
  elif [[ "${JANUS_ALLOW_ADHOC:-0}" == "1" ]]; then
    SIGN_IDENTITY="-"
    SIGN_MODE="adhoc_dev"
  else
    echo "error: no 'Developer ID Application:' signing identity found (set JANUS_SIGN_IDENTITY or JANUS_ALLOW_ADHOC=1)" >&2
    exit 1
  fi
fi

if [[ -n "${NOTARIZE_PROFILE}" && "${SIGN_IDENTITY}" == "-" ]]; then
  echo "error: --notarize requires a Developer ID signing identity (cannot notarize ad-hoc build)" >&2
  exit 1
fi

echo "Signing mode: ${SIGN_MODE}"

SPARKLE_DIST="$("${SCRIPT_DIR}/sparkle-tools.sh")"

PRODUCTS=(JanusHostApp janus janus-mcp janus-launcher JanusTestTargetApp)
for product in "${PRODUCTS[@]}"; do
  echo "Building release product: ${product}"
  swift build -c release --product "${product}"
done

BIN_DIR="$(swift build -c release --show-bin-path)"
for product in "${PRODUCTS[@]}"; do
  if [[ ! -x "${BIN_DIR}/${product}" ]]; then
    echo "error: built binary missing or not executable: ${BIN_DIR}/${product}" >&2
    exit 1
  fi
done

rm -rf "${DIST_DIR}"
mkdir -p "${DIST_DIR}"

# Assemble JanusHost.app
HOST_APP="${DIST_DIR}/JanusHost.app"
HELPERS_DIR="${HOST_APP}/Contents/Helpers"
FRAMEWORKS_DIR="${HOST_APP}/Contents/Frameworks"
NOTICES_DIR="${HOST_APP}/Contents/Resources/ThirdPartyNotices"
mkdir -p \
  "${HOST_APP}/Contents/MacOS" \
  "${HOST_APP}/Contents/Resources" \
  "${HOST_APP}/Contents/Library/LaunchAgents" \
  "${HELPERS_DIR}" \
  "${FRAMEWORKS_DIR}" \
  "${NOTICES_DIR}"

cp -f "${BIN_DIR}/JanusHostApp" "${HOST_APP}/Contents/MacOS/JanusHostApp"
chmod 755 "${HOST_APP}/Contents/MacOS/JanusHostApp"

HOST_SDK_VER="$(xcrun --sdk macosx --show-sdk-version)"
echo "Verifying Mach-O LC_BUILD_VERSION on JanusHostApp (host macosx SDK=${HOST_SDK_VER})"
python3 - "${HOST_APP}/Contents/MacOS/JanusHostApp" "${HOST_SDK_VER}" <<'PY'
import re
import subprocess
import sys

bin_path = sys.argv[1]
host_sdk = sys.argv[2].strip()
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
    print(f"error: missing LC_BUILD_VERSION minos/sdk in {bin_path} (minos={minos!r}, sdk={sdk!r})", file=sys.stderr)
    sys.exit(1)

if ver_tuple(minos) < (26, 0) or ver_tuple(sdk) < (26, 0):
    print(
        f"error: JanusHostApp LC_BUILD_VERSION too old: minos={minos}, sdk={sdk} (expected >= 26.0, host_sdk={host_sdk})",
        file=sys.stderr,
    )
    sys.exit(1)

print(f"LC_BUILD_VERSION OK: minos={minos} sdk={sdk} (host_sdk={host_sdk})")
PY

ACTOOL_WORK="$(mktemp -d "${TMPDIR:-/tmp}/janus-actool.XXXXXX")"
xcrun actool \
  --compile "${ACTOOL_WORK}" \
  --platform macosx \
  --minimum-deployment-target 26.0 \
  --app-icon JanusHost \
  --output-partial-info-plist "${ACTOOL_WORK}/partial.plist" \
  --include-all-app-icons \
  "${HOST_ICON_BUNDLE}" >/dev/null
if [[ ! -s "${ACTOOL_WORK}/Assets.car" ]]; then
  echo "error: actool failed to produce Assets.car from ${HOST_ICON_BUNDLE}" >&2
  rm -rf "${ACTOOL_WORK}"
  exit 1
fi
cp -f "${ACTOOL_WORK}/Assets.car" "${HOST_APP}/Contents/Resources/Assets.car"
chmod 644 "${HOST_APP}/Contents/Resources/Assets.car"
rm -rf "${ACTOOL_WORK}"

cp -f "${HOST_ICON}" "${HOST_APP}/Contents/Resources/JanusHost.icns"
chmod 644 "${HOST_APP}/Contents/Resources/JanusHost.icns"
if [[ ! -s "${HOST_APP}/Contents/Resources/JanusHost.icns" ]]; then
  echo "error: missing non-empty JanusHost.icns in app bundle" >&2
  exit 1
fi
cp -f "${HOST_PLIST}" "${HOST_APP}/Contents/Info.plist"
python3 - "${HOST_APP}/Contents/Info.plist" "${JANUS_VERSION}" <<'PY'
import pathlib
import plistlib
import sys

plist_path = pathlib.Path(sys.argv[1])
version = sys.argv[2]
with plist_path.open("rb") as fh:
    data = plistlib.load(fh)
data["CFBundleShortVersionString"] = version
with plist_path.open("wb") as fh:
    plistlib.dump(data, fh, sort_keys=True)
PY
printf 'APPL????' > "${HOST_APP}/Contents/PkgInfo"

# Embed Sparkle.framework and license notice
SPARKLE_FW="${FRAMEWORKS_DIR}/Sparkle.framework"
ditto "${SPARKLE_DIST}/Sparkle.framework" "${SPARKLE_FW}"
cp -f "${SPARKLE_DIST}/LICENSE" "${NOTICES_DIR}/Sparkle-LICENSE.txt"

EMBEDDED_AGENT_PLIST="${HOST_APP}/Contents/Library/LaunchAgents/com.lixiaolai.janus.host.plist"
python3 - "${HOST_LAUNCHAGENT_PLIST}" "${EMBEDDED_AGENT_PLIST}" <<'PY'
import pathlib
import plistlib
import sys

src = pathlib.Path(sys.argv[1])
dst = pathlib.Path(sys.argv[2])
with src.open("rb") as fh:
    data = plistlib.load(fh)

data.pop("ProgramArguments", None)
data["BundleProgram"] = "Contents/MacOS/JanusHostApp"
data["Label"] = "com.lixiaolai.janus.host"
data["LimitLoadToSessionType"] = "Aqua"
data["ProcessType"] = "Interactive"
data["KeepAlive"] = {"SuccessfulExit": False}
data["Umask"] = 63

with dst.open("wb") as fh:
    plistlib.dump(data, fh, sort_keys=True)
PY
plutil -lint "${EMBEDDED_AGENT_PLIST}" >/dev/null

# Stage thin CLI, MCP & standalone launcher adapters inside Contents/Helpers and dist/
for helper in janus janus-mcp janus-launcher; do
  cp -f "${BIN_DIR}/${helper}" "${HELPERS_DIR}/${helper}"
  cp -f "${BIN_DIR}/${helper}" "${DIST_DIR}/${helper}"
  chmod 755 "${HELPERS_DIR}/${helper}" "${DIST_DIR}/${helper}"
done

# Assemble JanusTestTargetApp.app
TEST_APP="${DIST_DIR}/JanusTestTargetApp.app"
mkdir -p "${TEST_APP}/Contents/MacOS"
cp -f "${BIN_DIR}/JanusTestTargetApp" "${TEST_APP}/Contents/MacOS/JanusTestTargetApp"
chmod 755 "${TEST_APP}/Contents/MacOS/JanusTestTargetApp"
cat > "${TEST_APP}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>JanusTestTargetApp</string>
	<key>CFBundleIdentifier</key>
	<string>com.lixiaolai.janus.test-target</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>JanusTestTargetApp</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${JANUS_VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${BUILD_VERSION}</string>
	<key>LSMinimumSystemVersion</key>
	<string>26.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST
printf 'APPL????' > "${TEST_APP}/Contents/PkgInfo"

SIGN_ARGS=(--force)
if [[ "${SIGN_IDENTITY}" != "-" ]]; then
  SIGN_ARGS+=(--options runtime --timestamp)
fi

echo "Signing Sparkle.framework inside-out"
SPARKLE_VER_DIR="${SPARKLE_FW}/Versions/Current"
codesign "${SIGN_ARGS[@]}" --preserve-metadata=entitlements --sign "${SIGN_IDENTITY}" "${SPARKLE_VER_DIR}/XPCServices/Downloader.xpc" >/dev/null
codesign "${SIGN_ARGS[@]}" --sign "${SIGN_IDENTITY}" "${SPARKLE_VER_DIR}/XPCServices/Installer.xpc" >/dev/null
codesign "${SIGN_ARGS[@]}" --sign "${SIGN_IDENTITY}" "${SPARKLE_VER_DIR}/Autoupdate" >/dev/null
codesign "${SIGN_ARGS[@]}" --sign "${SIGN_IDENTITY}" "${SPARKLE_VER_DIR}/Updater.app" >/dev/null
codesign "${SIGN_ARGS[@]}" --sign "${SIGN_IDENTITY}" "${SPARKLE_FW}" >/dev/null
codesign --verify --deep --strict --all-architectures "${SPARKLE_FW}"

echo "Signing JanusHost.app/Contents/Helpers/*"
codesign "${SIGN_ARGS[@]}" --identifier "com.lixiaolai.janus.cli" --sign "${SIGN_IDENTITY}" "${HELPERS_DIR}/janus" >/dev/null
codesign "${SIGN_ARGS[@]}" --identifier "com.lixiaolai.janus.mcp" --sign "${SIGN_IDENTITY}" "${HELPERS_DIR}/janus-mcp" >/dev/null
codesign "${SIGN_ARGS[@]}" --identifier "com.lixiaolai.janus.launcher" --sign "${SIGN_IDENTITY}" "${HELPERS_DIR}/janus-launcher" >/dev/null

echo "Signing dist/{janus,janus-mcp,janus-launcher}"
codesign "${SIGN_ARGS[@]}" --identifier "com.lixiaolai.janus.cli" --sign "${SIGN_IDENTITY}" "${DIST_DIR}/janus" >/dev/null
codesign "${SIGN_ARGS[@]}" --identifier "com.lixiaolai.janus.mcp" --sign "${SIGN_IDENTITY}" "${DIST_DIR}/janus-mcp" >/dev/null
codesign "${SIGN_ARGS[@]}" --identifier "com.lixiaolai.janus.launcher" --sign "${SIGN_IDENTITY}" "${DIST_DIR}/janus-launcher" >/dev/null

echo "Signing dist/JanusHost.app"
codesign "${SIGN_ARGS[@]}" --entitlements "${ENTITLEMENTS}" --sign "${SIGN_IDENTITY}" "${HOST_APP}" >/dev/null
codesign --verify --deep --strict "${HOST_APP}"

echo "Signing dist/JanusTestTargetApp.app"
codesign "${SIGN_ARGS[@]}" --sign "${SIGN_IDENTITY}" "${TEST_APP}" >/dev/null
codesign --verify --deep --strict "${TEST_APP}"

echo "Verifying helper and CLI signatures"
for bin in \
  "${HELPERS_DIR}/janus" \
  "${HELPERS_DIR}/janus-mcp" \
  "${HELPERS_DIR}/janus-launcher" \
  "${DIST_DIR}/janus" \
  "${DIST_DIR}/janus-mcp" \
  "${DIST_DIR}/janus-launcher"; do
  codesign --verify --strict "${bin}"
done

echo "Checking privilege-boundary linkages via otool -L"
FORBIDDEN_RE='/(Sparkle|AppKit|ApplicationServices|ScreenCaptureKit|OSAKit|CoreGraphics)\.framework/'
for bin in \
  "${DIST_DIR}/janus" \
  "${DIST_DIR}/janus-mcp" \
  "${DIST_DIR}/janus-launcher" \
  "${HELPERS_DIR}/janus" \
  "${HELPERS_DIR}/janus-mcp" \
  "${HELPERS_DIR}/janus-launcher"; do
  if otool -L "${bin}" | grep -E "${FORBIDDEN_RE}" >/dev/null; then
    echo "error: forbidden UI/TCC/updater framework linked by ${bin}:" >&2
    otool -L "${bin}" | grep -E "${FORBIDDEN_RE}" >&2
    exit 1
  fi
done

if ! otool -L "${HOST_APP}/Contents/MacOS/JanusHostApp" | grep -F '@rpath/Sparkle.framework/Versions/B/Sparkle' >/dev/null; then
  echo "error: JanusHostApp does not link @rpath/Sparkle.framework/Versions/B/Sparkle" >&2
  otool -L "${HOST_APP}/Contents/MacOS/JanusHostApp" >&2
  exit 1
fi

if [[ -n "${NOTARIZE_PROFILE}" ]]; then
  WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/janus-release.XXXXXX")"
  APP_ZIP="${WORK_TMP}/JanusHost.app.zip"
  echo "Notarizing dist/JanusHost.app with keychain profile: ${NOTARIZE_PROFILE}"
  ditto -c -k --keepParent "${HOST_APP}" "${APP_ZIP}"
  xcrun notarytool submit "${APP_ZIP}" --keychain-profile "${NOTARIZE_PROFILE}" --no-s3-acceleration --wait
  xcrun stapler staple "${HOST_APP}"
  xcrun stapler validate "${HOST_APP}"
  codesign --verify --deep --strict "${HOST_APP}"
fi

if [[ -n "${DMG_OUTPUT}" ]]; then
  if [[ -z "${WORK_TMP}" ]]; then
    WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/janus-release.XXXXXX")"
  fi
  DMG_STAGE="${WORK_TMP}/dmg-stage"
  mkdir -p "${DMG_STAGE}" "$(dirname "${DMG_OUTPUT}")"
  ditto "${HOST_APP}" "${DMG_STAGE}/JanusHost.app"
  ln -s /Applications "${DMG_STAGE}/Applications"

  echo "Creating DMG: ${DMG_OUTPUT}"
  hdiutil create \
    -volname "Janus ${JANUS_VERSION}" \
    -srcfolder "${DMG_STAGE}" \
    -ov \
    -format UDZO \
    "${DMG_OUTPUT}" >/dev/null

  if [[ "${SIGN_IDENTITY}" != "-" ]]; then
    echo "Signing DMG: ${DMG_OUTPUT}"
    codesign --force --timestamp --sign "${SIGN_IDENTITY}" "${DMG_OUTPUT}" >/dev/null
  fi

  if [[ -n "${NOTARIZE_PROFILE}" ]]; then
    echo "Notarizing DMG: ${DMG_OUTPUT}"
    xcrun notarytool submit "${DMG_OUTPUT}" --keychain-profile "${NOTARIZE_PROFILE}" --no-s3-acceleration --wait
    xcrun stapler staple "${DMG_OUTPUT}"
    xcrun stapler validate "${DMG_OUTPUT}"
  fi
fi

echo "Build and verification succeeded: ${DIST_DIR} (mode=${SIGN_MODE})"
