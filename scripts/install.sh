#!/usr/bin/env bash
set -euo pipefail

NEX_VERSION="${NEX_VERSION:-latest}"
BASE_URL="${BASE_URL:-https://veyndnex.com/downloads}"
BASE_URL="${BASE_URL%/}"
VERIFY_CHECKSUM="${VERIFY_CHECKSUM:-true}"
ADD_TO_PATH="${ADD_TO_PATH:-true}"
FALLBACK_VERSION="0.9.0-beta.1"

log() {
  echo "[setup-nex] $*"
}

err() {
  echo "[setup-nex] ERROR: $*" >&2
}

to_lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

detect_os() {
  local uname_s
  uname_s="$(uname -s)"
  case "${uname_s}" in
    Linux)  echo "linux" ;;
    Darwin) echo "darwin" ;;
    *)
      err "Unsupported operating system: ${uname_s}"
      exit 1
      ;;
  esac
}

detect_arch() {
  local uname_m
  uname_m="$(uname -m)"
  case "${uname_m}" in
    x86_64|amd64)   echo "amd64" ;;
    aarch64|arm64)  echo "arm64" ;;
    *)
      err "Unsupported CPU architecture: ${uname_m}"
      exit 1
      ;;
  esac
}

compute_sha256() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file}" | awk '{print $1}'
  else
    err "Neither sha256sum nor shasum is available for SHA-256 verification."
    exit 1
  fi
}

parse_latest_version() {
  local json_file="$1"
  local parsed=""
  if command -v python3 >/dev/null 2>&1; then
    parsed="$(python3 -c '
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
    v = data.get("version", "")
    if isinstance(v, str):
        print(v.strip())
except Exception:
    pass
' "${json_file}" 2>/dev/null || true)"
  elif command -v jq >/dev/null 2>&1; then
    parsed="$(jq -r '.version // empty' "${json_file}" 2>/dev/null || true)"
  else
    parsed="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${json_file}" | head -n 1 || true)"
  fi
  printf '%s' "${parsed}"
}

OS="$(detect_os)"
ARCH="$(detect_arch)"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

RESOLVED_VERSION=""
RELEASE_URL=""

if [[ -z "${NEX_VERSION}" || "${NEX_VERSION}" == "latest" ]]; then
  RELEASE_URL="${BASE_URL}/latest"
  LATEST_JSON="${TMP_DIR}/latest.json"
  log "Resolving latest version from ${RELEASE_URL}/latest.json..."
  if curl -fsSL "${RELEASE_URL}/latest.json" -o "${LATEST_JSON}" 2>/dev/null; then
    RESOLVED_VERSION="$(parse_latest_version "${LATEST_JSON}")"
    while [[ "${RESOLVED_VERSION}" == v* ]]; do
      RESOLVED_VERSION="${RESOLVED_VERSION#v}"
    done
  fi
  if [[ -z "${RESOLVED_VERSION}" ]]; then
    log "Warning: could not fetch or parse latest.json; falling back to ${FALLBACK_VERSION}."
    RESOLVED_VERSION="${FALLBACK_VERSION}"
  fi
else
  RESOLVED_VERSION="${NEX_VERSION}"
  while [[ "${RESOLVED_VERSION}" == v* ]]; do
    RESOLVED_VERSION="${RESOLVED_VERSION#v}"
  done
  if [[ -z "${RESOLVED_VERSION}" ]]; then
    err "Invalid NEX_VERSION='${NEX_VERSION}'."
    exit 1
  fi
  RELEASE_URL="${BASE_URL}/v${RESOLVED_VERSION}"
fi

# Try GoReleaser archive naming (nex-engine_<os>_<arch>.tar.gz) first, then legacy
# versioned archive naming (nex-<version>-<os>-<arch>.tar.gz).
CANDIDATE_NAMES=(
  "nex-engine_${OS}_${ARCH}.tar.gz"
  "nex-${RESOLVED_VERSION}-${OS}-${ARCH}.tar.gz"
)
CANDIDATE_BASES=("${RELEASE_URL}")
if [[ "${RELEASE_URL}" == "${BASE_URL}/latest" ]]; then
  CANDIDATE_BASES+=("${BASE_URL}/v${RESOLVED_VERSION}" "${BASE_URL}/${RESOLVED_VERSION}")
else
  CANDIDATE_BASES+=("${BASE_URL}/${RESOLVED_VERSION}")
fi

ARCHIVE_NAME=""
ARCHIVE_PATH=""
DOWNLOADED_BASE=""
TRIED_URLS=()
for base in "${CANDIDATE_BASES[@]}"; do
  for candidate in "${CANDIDATE_NAMES[@]}"; do
    candidate_url="${base}/${candidate}"
    candidate_path="${TMP_DIR}/${candidate}"
    TRIED_URLS+=("${candidate_url}")
    log "Downloading ${candidate_url}..."
    if curl -fsSL "${candidate_url}" -o "${candidate_path}" 2>/dev/null; then
      ARCHIVE_NAME="${candidate}"
      ARCHIVE_PATH="${candidate_path}"
      DOWNLOADED_BASE="${base}"
      break 2
    fi
  done
done

if [[ -z "${ARCHIVE_NAME}" || ! -f "${ARCHIVE_PATH}" ]]; then
  err "Failed to download Nex Engine archive for ${OS}/${ARCH} (tried: ${TRIED_URLS[*]})."
  exit 1
fi
RELEASE_URL="${DOWNLOADED_BASE}"

if [[ "$(to_lower "${VERIFY_CHECKSUM}")" == "true" ]]; then
  CHECKSUMS_URL="${RELEASE_URL}/checksums.txt"
  CHECKSUMS_PATH="${TMP_DIR}/checksums.txt"
  log "Downloading checksums from ${CHECKSUMS_URL}..."
  if ! curl -fsSL "${CHECKSUMS_URL}" -o "${CHECKSUMS_PATH}"; then
    err "Failed to download checksums.txt from ${CHECKSUMS_URL} (verify-checksum=true)."
    exit 1
  fi

  EXPECTED_HASH="$(awk -v target="${ARCHIVE_NAME}" '
    {
      fname = $2
      sub(/^\*/, "", fname)
      sub(/^\.\//, "", fname)
      if (fname == target) {
        print tolower($1)
        exit
      }
    }
  ' "${CHECKSUMS_PATH}")"

  if [[ -z "${EXPECTED_HASH}" ]]; then
    err "No checksum entry found for '${ARCHIVE_NAME}' in checksums.txt."
    exit 1
  fi

  ACTUAL_HASH="$(to_lower "$(compute_sha256 "${ARCHIVE_PATH}")")"

  if [[ "${ACTUAL_HASH}" != "${EXPECTED_HASH}" ]]; then
    err "SHA-256 checksum mismatch for ${ARCHIVE_NAME}!"
    err "  Expected: ${EXPECTED_HASH}"
    err "  Actual:   ${ACTUAL_HASH}"
    exit 1
  fi
  log "SHA-256 checksum verified (${ACTUAL_HASH})."
else
  log "Skipping SHA-256 checksum verification (verify-checksum=${VERIFY_CHECKSUM})."
fi

EXTRACT_DIR="${TMP_DIR}/extract"
mkdir -p "${EXTRACT_DIR}"
tar -xzf "${ARCHIVE_PATH}" -C "${EXTRACT_DIR}"

INSTALL_BASE="${RUNNER_TOOL_CACHE:-${HOME}/.nex}"
INSTALL_DIR="${INSTALL_BASE}/nex/${RESOLVED_VERSION}/bin"
mkdir -p "${INSTALL_DIR}"

FOUND_NEX="$(find "${EXTRACT_DIR}" -type f -name "nex" | head -n 1 || true)"
if [[ -z "${FOUND_NEX}" ]]; then
  err "Archive ${ARCHIVE_NAME} did not contain a 'nex' binary."
  exit 1
fi

NEX_PATH="${INSTALL_DIR}/nex"
cp "${FOUND_NEX}" "${NEX_PATH}"
chmod +x "${NEX_PATH}"

NEXD_PATH=""
FOUND_NEXD="$(find "${EXTRACT_DIR}" -type f -name "nexd" | head -n 1 || true)"
if [[ -n "${FOUND_NEXD}" ]]; then
  NEXD_PATH="${INSTALL_DIR}/nexd"
  cp "${FOUND_NEXD}" "${NEXD_PATH}"
  chmod +x "${NEXD_PATH}"
fi

if [[ "$(to_lower "${ADD_TO_PATH}")" == "true" && -n "${GITHUB_PATH:-}" ]]; then
  echo "${INSTALL_DIR}" >> "${GITHUB_PATH}"
  log "Added ${INSTALL_DIR} to GITHUB_PATH."
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "version=${RESOLVED_VERSION}"
    echo "nex-path=${NEX_PATH}"
    echo "nexd-path=${NEXD_PATH}"
  } >> "${GITHUB_OUTPUT}"
fi

log "Installed Nex Engine ${RESOLVED_VERSION} to ${INSTALL_DIR}."
