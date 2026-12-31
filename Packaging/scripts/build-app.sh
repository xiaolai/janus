#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
cd "${REPO_ROOT}"

DIST_DIR="${REPO_ROOT}/dist"
VERSION_FILE="${REPO_ROOT}/VERSION"
ENTITLEMENTS="${REPO_ROOT}/Packaging/JanusHost.entitlements"
HOST_PLIST="${REPO_ROOT}/Packaging/Info.plist"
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

if [[ ! -f "${HOST_PLIST}" ]]; then
  echo "error: missing ${HOST_PLIST}" >&2
  exit 1
fi
if [[ ! -f "${ENTITLEMENTS}" ]]; then
  echo "error: missing ${ENTITLEMENTS}" >&2
  exit 1
fi
if [[ ! -f "${HOST_LAUNCHAGENT_PLIST}" ]]; then
  echo "error: missing ${HOST_LAUNCHAGENT_PLIST}" >&2
  exit 1
fi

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

echo "Signing mode: ${SIGN_MODE}"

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
mkdir -p "${HOST_APP}/Contents/MacOS" "${HOST_APP}/Contents/Library/LaunchAgents"
cp -f "${BIN_DIR}/JanusHostApp" "${HOST_APP}/Contents/MacOS/JanusHostApp"
chmod 755 "${HOST_APP}/Contents/MacOS/JanusHostApp"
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

# Copy thin CLI, MCP & standalone launcher adapters
cp -f "${BIN_DIR}/janus" "${DIST_DIR}/janus"
cp -f "${BIN_DIR}/janus-mcp" "${DIST_DIR}/janus-mcp"
cp -f "${BIN_DIR}/janus-launcher" "${DIST_DIR}/janus-launcher"
chmod 755 "${DIST_DIR}/janus" "${DIST_DIR}/janus-mcp" "${DIST_DIR}/janus-launcher"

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
	<string>2</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST
printf 'APPL????' > "${TEST_APP}/Contents/PkgInfo"

COMMON_SIGN_ARGS=(--force --options runtime)
if [[ "${SIGN_IDENTITY}" != "-" ]]; then
  COMMON_SIGN_ARGS+=(--timestamp)
fi

echo "Signing dist/JanusHost.app"
codesign "${COMMON_SIGN_ARGS[@]}" --entitlements "${ENTITLEMENTS}" --sign "${SIGN_IDENTITY}" "${HOST_APP}" >/dev/null

echo "Signing dist/janus"
codesign "${COMMON_SIGN_ARGS[@]}" --identifier "com.lixiaolai.janus.cli" --sign "${SIGN_IDENTITY}" "${DIST_DIR}/janus" >/dev/null

echo "Signing dist/janus-mcp"
codesign "${COMMON_SIGN_ARGS[@]}" --identifier "com.lixiaolai.janus.mcp" --sign "${SIGN_IDENTITY}" "${DIST_DIR}/janus-mcp" >/dev/null

echo "Signing dist/janus-launcher"
codesign "${COMMON_SIGN_ARGS[@]}" --identifier "com.lixiaolai.janus.launcher" --sign "${SIGN_IDENTITY}" "${DIST_DIR}/janus-launcher" >/dev/null

echo "Signing dist/JanusTestTargetApp.app"
codesign "${COMMON_SIGN_ARGS[@]}" --sign "${SIGN_IDENTITY}" "${TEST_APP}" >/dev/null

echo "Verifying signatures"
codesign --verify --deep --strict "${HOST_APP}"
codesign --verify --strict "${DIST_DIR}/janus"
codesign --verify --strict "${DIST_DIR}/janus-mcp"
codesign --verify --strict "${DIST_DIR}/janus-launcher"
codesign --verify --deep --strict "${TEST_APP}"

echo "Checking privilege-boundary linkages via otool -L"
FORBIDDEN_RE='/(AppKit|ApplicationServices|ScreenCaptureKit)\.framework/'
for bin in "${DIST_DIR}/janus" "${DIST_DIR}/janus-mcp" "${DIST_DIR}/janus-launcher"; do
  if otool -L "${bin}" | grep -E "${FORBIDDEN_RE}" >/dev/null; then
    echo "error: forbidden UI/TCC framework linked by ${bin}:" >&2
    otool -L "${bin}" | grep -E "${FORBIDDEN_RE}" >&2
    exit 1
  fi
done

echo "Build and verification succeeded: ${DIST_DIR} (mode=${SIGN_MODE})"
