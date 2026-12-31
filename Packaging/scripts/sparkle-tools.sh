#!/usr/bin/env bash
set -euo pipefail

SPARKLE_VERSION="2.11.0"
SPARKLE_ARCHIVE_NAME="Sparkle-${SPARKLE_VERSION}.tar.xz"
SPARKLE_URL="https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/${SPARKLE_ARCHIVE_NAME}"
SPARKLE_SHA256="34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e"

CACHE_ROOT="${JANUS_SPARKLE_CACHE:-${HOME}/Library/Caches/janus/sparkle}"
ARCHIVE_PATH="${CACHE_ROOT}/${SPARKLE_ARCHIVE_NAME}"
DIST_ROOT="${CACHE_ROOT}/${SPARKLE_VERSION}"

verify_sha256() {
  local file_path="$1"
  local actual
  actual="$(shasum -a 256 "${file_path}" | awk '{print $1}')"
  if [[ "${actual}" != "${SPARKLE_SHA256}" ]]; then
    echo "error: SHA-256 mismatch for ${file_path} (expected ${SPARKLE_SHA256}, got ${actual})" >&2
    return 1
  fi
}

validate_dist() {
  local root="$1"
  [[ -d "${root}/Sparkle.framework" ]] || return 1
  [[ -f "${root}/LICENSE" ]] || return 1
  [[ -x "${root}/bin/sign_update" ]] || return 1
  [[ -x "${root}/bin/generate_keys" ]] || return 1
  [[ -x "${root}/bin/generate_appcast" ]] || return 1
}

mkdir -p "${CACHE_ROOT}"

WORK_TMP=""
cleanup() {
  if [[ -n "${WORK_TMP}" && -d "${WORK_TMP}" ]]; then
    rm -rf "${WORK_TMP}"
  fi
}
trap cleanup EXIT

if [[ -f "${ARCHIVE_PATH}" ]]; then
  if ! verify_sha256 "${ARCHIVE_PATH}"; then
    echo "info: removing corrupted cached archive ${ARCHIVE_PATH}" >&2
    rm -f "${ARCHIVE_PATH}"
  fi
fi

if ! validate_dist "${DIST_ROOT}"; then
  WORK_TMP="$(mktemp -d "${CACHE_ROOT}/.sparkle-tmp.XXXXXX")"

  if [[ ! -f "${ARCHIVE_PATH}" ]]; then
    echo "info: downloading ${SPARKLE_ARCHIVE_NAME}" >&2
    tmp_archive="${WORK_TMP}/${SPARKLE_ARCHIVE_NAME}"
    curl -fsSL --retry 3 -o "${tmp_archive}" "${SPARKLE_URL}"
    verify_sha256 "${tmp_archive}"
    mv -f "${tmp_archive}" "${ARCHIVE_PATH}"
  fi

  extract_dir="${WORK_TMP}/extract"
  stage_dir="${WORK_TMP}/stage"
  mkdir -p "${extract_dir}" "${stage_dir}"
  tar -xJf "${ARCHIVE_PATH}" -C "${extract_dir}"

  if [[ ! -d "${extract_dir}/Sparkle.framework" || ! -f "${extract_dir}/LICENSE" || ! -d "${extract_dir}/bin" ]]; then
    echo "error: unexpected archive layout in ${ARCHIVE_PATH}" >&2
    exit 1
  fi

  ditto "${extract_dir}/Sparkle.framework" "${stage_dir}/Sparkle.framework"
  cp -f "${extract_dir}/LICENSE" "${stage_dir}/LICENSE"
  ditto "${extract_dir}/bin" "${stage_dir}/bin"

  if ! validate_dist "${stage_dir}"; then
    echo "error: extracted Sparkle ${SPARKLE_VERSION} distribution failed validation" >&2
    exit 1
  fi

  rm -rf "${DIST_ROOT}"
  mv "${stage_dir}" "${DIST_ROOT}"
fi

if ! validate_dist "${DIST_ROOT}"; then
  echo "error: Sparkle ${SPARKLE_VERSION} distribution invalid at ${DIST_ROOT}" >&2
  exit 1
fi

printf '%s\n' "${DIST_ROOT}"
