#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACTION_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ACTION_YML="${ACTION_DIR}/action.yml"
INSTALL_SH="${ACTION_DIR}/scripts/install.sh"

pass() { echo "[PASS] $*"; }
fail() { echo "[FAIL] $*" >&2; exit 1; }

# 1. Validate action.yml syntax and required fields via python3
echo "==> Step 1: Validating action.yml via python3..."
python3 - "${ACTION_YML}" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    raw = f.read()

try:
    import yaml
    data = yaml.safe_load(raw)
except ImportError:
    print("PyYAML not installed; falling back to structural validation.")
    for required in ("name:", "author:", "description:", "branding:", "inputs:", "outputs:", "runs:"):
        assert required in raw, f"Missing top-level key {required}"
    sys.exit(0)

assert isinstance(data, dict), "action.yml root must be a mapping"
assert data.get("name") == "Setup Nex Engine", f"Unexpected name: {data.get('name')}"
assert data.get("author") == "Veynd Nex", f"Unexpected author: {data.get('author')}"
assert data.get("branding") == {"icon": "box", "color": "blue"}, f"Unexpected branding: {data.get('branding')}"

for inp in (
    "version",
    "base-url",
    "sha256",
    "verify-checksum",
    "verify-cosign",
    "docker-sock",
    "cache-buildkit",
    "start-daemon",
    "namespace",
    "daemon-socket",
    "add-to-path",
):
    assert inp in data.get("inputs", {}), f"Missing input: {inp}"

assert str(data["inputs"]["start-daemon"]["default"]).lower() == "true", "start-daemon default must be 'true'"
assert str(data["inputs"]["verify-cosign"]["default"]).lower() == "true", "verify-cosign default must be 'true'"
assert str(data["inputs"]["cache-buildkit"]["default"]).lower() == "true", "cache-buildkit default must be 'true'"
assert str(data["inputs"]["docker-sock"]["default"]).lower() == "false", "docker-sock default must be 'false'"
assert str(data["inputs"]["namespace"]["default"]) == "ci", "namespace default must be 'ci'"

for out in ("version", "nex-version", "nex-path", "nexd-path", "socket-path", "buildkit-cache-dir"):
    assert out in data.get("outputs", {}), f"Missing output: {out}"

assert "@v4" not in raw and "@main" not in raw, "action.yml must not reference unpinned @v4 or @main actions"
assert "--docker-socket" in raw, "action.yml must pass --docker-socket when docker-sock is enabled"
assert "--default-namespace" in raw, "action.yml must pass --default-namespace when namespace is configured"

assert data.get("runs", {}).get("using") == "composite", "runs.using must be 'composite'"
steps = data.get("runs", {}).get("steps", [])
assert len(steps) >= 3, f"Expected at least 3 composite steps, got {len(steps)}"
print("YAML syntax and schema validated with PyYAML.")
PY
pass "action.yml is valid"

# 2. Prepare temporary local HTTP server with fake release artifacts
echo "==> Step 2: Preparing mock release server..."
WORK_DIR="$(mktemp -d)"
SERVER_PID=""

cleanup() {
  if [[ -n "${SERVER_PID}" ]]; then
    kill "${SERVER_PID}" 2>/dev/null || true
    wait "${SERVER_PID}" 2>/dev/null || true
  fi
  rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

case "$(uname -s)" in
  Linux)  OS="linux" ;;
  Darwin) OS="darwin" ;;
  *)      fail "Unsupported OS for local smoke test: $(uname -s)" ;;
esac

case "$(uname -m)" in
  x86_64|amd64)  ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *)             fail "Unsupported arch for local smoke test: $(uname -m)" ;;
esac

VERSION="0.9.0-beta.1"
ARCHIVE_NAME="nex-${VERSION}-${OS}-${ARCH}.tar.gz"
SERVE_DIR="${WORK_DIR}/www"
STAGE_DIR="${WORK_DIR}/stage"
mkdir -p "${SERVE_DIR}/latest" "${STAGE_DIR}"

cat > "${STAGE_DIR}/nex" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then
  echo "nex 0.9.0-beta.1"
  exit 0
fi
echo "fake nex"
EOF
chmod +x "${STAGE_DIR}/nex"

cat > "${STAGE_DIR}/nexd" <<'EOF'
#!/usr/bin/env bash
echo "fake nexd"
EOF
chmod +x "${STAGE_DIR}/nexd"

tar -czf "${SERVE_DIR}/latest/${ARCHIVE_NAME}" -C "${STAGE_DIR}" nex nexd

cat > "${SERVE_DIR}/latest/latest.json" <<EOF
{"version": "${VERSION}"}
EOF

if command -v sha256sum >/dev/null 2>&1; then
  SHA256="$(sha256sum "${SERVE_DIR}/latest/${ARCHIVE_NAME}" | awk '{print $1}')"
elif command -v shasum >/dev/null 2>&1; then
  SHA256="$(shasum -a 256 "${SERVE_DIR}/latest/${ARCHIVE_NAME}" | awk '{print $1}')"
else
  fail "Neither sha256sum nor shasum found"
fi

echo "${SHA256}  ${ARCHIVE_NAME}" > "${SERVE_DIR}/latest/checksums.txt"

PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
python3 -m http.server "${PORT}" --bind 127.0.0.1 --directory "${SERVE_DIR}" >/dev/null 2>&1 &
SERVER_PID=$!

# Wait for HTTP server to accept connections
for _ in $(seq 1 30); do
  if curl -fsS "http://127.0.0.1:${PORT}/latest/latest.json" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
pass "Mock release server running on http://127.0.0.1:${PORT}"

# 3. Run install.sh against valid server and verify outputs & binary
echo "==> Step 3: Running scripts/install.sh against mock server..."
TOOL_CACHE="${WORK_DIR}/tool_cache"
GH_PATH="${WORK_DIR}/github_path"
GH_OUT="${WORK_DIR}/github_output"
GH_ENV="${WORK_DIR}/github_env"
RUNNER_TMP="${WORK_DIR}/runner_tmp"
mkdir -p "${TOOL_CACHE}" "${RUNNER_TMP}"
: > "${GH_PATH}"
: > "${GH_OUT}"
: > "${GH_ENV}"

RUNNER_TOOL_CACHE="${TOOL_CACHE}" \
RUNNER_TEMP="${RUNNER_TMP}" \
GITHUB_PATH="${GH_PATH}" \
GITHUB_OUTPUT="${GH_OUT}" \
GITHUB_ENV="${GH_ENV}" \
BASE_URL="http://127.0.0.1:${PORT}" \
NEX_VERSION="latest" \
VERIFY_CHECKSUM="true" \
ADD_TO_PATH="true" \
bash "${INSTALL_SH}"

EXPECTED_BIN_DIR="${TOOL_CACHE}/nex/${VERSION}/bin"
EXPECTED_NEX="${EXPECTED_BIN_DIR}/nex"
EXPECTED_NEXD="${EXPECTED_BIN_DIR}/nexd"
EXPECTED_CACHE_DIR="${RUNNER_TMP}/nex-buildkit"

[[ -x "${EXPECTED_NEX}" ]] || fail "Expected executable ${EXPECTED_NEX} not found"
[[ -x "${EXPECTED_NEXD}" ]] || fail "Expected executable ${EXPECTED_NEXD} not found"
[[ -d "${EXPECTED_CACHE_DIR}" ]] || fail "Expected BuildKit cache dir ${EXPECTED_CACHE_DIR} not created"

NEX_VER_OUT="$("${EXPECTED_NEX}" --version)"
[[ "${NEX_VER_OUT}" == *"${VERSION}"* ]] || fail "Unexpected nex --version output: ${NEX_VER_OUT}"

grep -Fxq "${EXPECTED_BIN_DIR}" "${GH_PATH}" || fail "GITHUB_PATH missing ${EXPECTED_BIN_DIR}"
grep -Fxq "version=${VERSION}" "${GH_OUT}" || fail "GITHUB_OUTPUT missing version=${VERSION}"
grep -Fxq "nex-version=${VERSION}" "${GH_OUT}" || fail "GITHUB_OUTPUT missing nex-version=${VERSION}"
grep -Fxq "nex-path=${EXPECTED_NEX}" "${GH_OUT}" || fail "GITHUB_OUTPUT missing nex-path=${EXPECTED_NEX}"
grep -Fxq "nexd-path=${EXPECTED_NEXD}" "${GH_OUT}" || fail "GITHUB_OUTPUT missing nexd-path=${EXPECTED_NEXD}"
grep -Fxq "buildkit-cache-dir=${EXPECTED_CACHE_DIR}" "${GH_OUT}" || fail "GITHUB_OUTPUT missing buildkit-cache-dir=${EXPECTED_CACHE_DIR}"
grep -Fxq "NEX_BUILDKIT_CACHE_DIR=${EXPECTED_CACHE_DIR}" "${GH_ENV}" || fail "GITHUB_ENV missing NEX_BUILDKIT_CACHE_DIR"
grep -Fxq "NEX_NAMESPACE=ci" "${GH_ENV}" || fail "GITHUB_ENV missing NEX_NAMESPACE=ci"

pass "Valid installation succeeded, nex --version='${NEX_VER_OUT}', GITHUB_PATH, GITHUB_OUTPUT & GITHUB_ENV verified"

# 4. Tamper with checksums.txt and assert install.sh fails closed
echo "==> Step 4: Verifying fail-closed behavior on tampered checksums.txt..."
echo "0000000000000000000000000000000000000000000000000000000000000000  ${ARCHIVE_NAME}" > "${SERVE_DIR}/latest/checksums.txt"

TAMPER_CACHE="${WORK_DIR}/tamper_cache"
mkdir -p "${TAMPER_CACHE}"

set +e
RUNNER_TOOL_CACHE="${TAMPER_CACHE}" \
BASE_URL="http://127.0.0.1:${PORT}" \
NEX_VERSION="latest" \
VERIFY_CHECKSUM="true" \
ADD_TO_PATH="false" \
bash "${INSTALL_SH}"
TAMPER_RC=$?
set -e

if [[ "${TAMPER_RC}" -eq 0 ]]; then
  fail "install.sh unexpectedly succeeded despite tampered checksums.txt!"
fi
if [[ -e "${TAMPER_CACHE}/nex/${VERSION}/bin/nex" ]]; then
  fail "Binary should not be installed when checksum verification fails!"
fi

pass "Tampered checksum rejected with exit code ${TAMPER_RC} (fail-closed verified)"

# 5. Regression test: latest.json returning leading 'v' (e.g. "v0.9.0-beta.1")
echo "==> Step 5: Regression test for latest.json leading-'v' version..."
echo "${SHA256}  ${ARCHIVE_NAME}" > "${SERVE_DIR}/latest/checksums.txt"
cat > "${SERVE_DIR}/latest/latest.json" <<EOF
{"version": "v${VERSION}"}
EOF

V_TOOL_CACHE="${WORK_DIR}/v_tool_cache"
V_GH_PATH="${WORK_DIR}/v_github_path"
V_GH_OUT="${WORK_DIR}/v_github_output"
V_LOG="${WORK_DIR}/v_install.log"
mkdir -p "${V_TOOL_CACHE}"
: > "${V_GH_PATH}"
: > "${V_GH_OUT}"

RUNNER_TOOL_CACHE="${V_TOOL_CACHE}" \
GITHUB_PATH="${V_GH_PATH}" \
GITHUB_OUTPUT="${V_GH_OUT}" \
BASE_URL="http://127.0.0.1:${PORT}" \
NEX_VERSION="latest" \
VERIFY_CHECKSUM="true" \
ADD_TO_PATH="true" \
bash "${INSTALL_SH}" >"${V_LOG}" 2>&1

V_EXPECTED_BIN_DIR="${V_TOOL_CACHE}/nex/${VERSION}/bin"
V_EXPECTED_NEX="${V_EXPECTED_BIN_DIR}/nex"
V_EXPECTED_NEXD="${V_EXPECTED_BIN_DIR}/nexd"

[[ -x "${V_EXPECTED_NEX}" ]] || fail "Expected executable ${V_EXPECTED_NEX} not found"
[[ -x "${V_EXPECTED_NEXD}" ]] || fail "Expected executable ${V_EXPECTED_NEXD} not found"
[[ ! -e "${V_TOOL_CACHE}/nex/v${VERSION}" ]] || fail "Install path must not retain leading 'v': ${V_TOOL_CACHE}/nex/v${VERSION}"

grep -Fxq "${V_EXPECTED_BIN_DIR}" "${V_GH_PATH}" || fail "GITHUB_PATH missing ${V_EXPECTED_BIN_DIR}"
grep -Fxq "version=${VERSION}" "${V_GH_OUT}" || fail "GITHUB_OUTPUT missing unprefixed version=${VERSION}"
grep -Fxq "nex-path=${V_EXPECTED_NEX}" "${V_GH_OUT}" || fail "GITHUB_OUTPUT missing nex-path=${V_EXPECTED_NEX}"
grep -Fxq "nexd-path=${V_EXPECTED_NEXD}" "${V_GH_OUT}" || fail "GITHUB_OUTPUT missing nexd-path=${V_EXPECTED_NEXD}"

if grep -q "vv${VERSION}" "${V_LOG}"; then
  fail "Install log contained double-v version string vv${VERSION}!"
fi
if grep -q "github.com/ABDULS21985/nex" "${V_LOG}"; then
  fail "Install log referenced private GitHub fallback URL!"
fi

pass "latest.json leading-'v' stripped cleanly (version=${VERSION}, no v-prefixed path, no vv/private fallback)"

# 6. Regression test: pinned v-prefixed version against /v<version>/ release dir & GoReleaser archive name
echo "==> Step 6: Testing pinned NEX_VERSION=v${VERSION} against /v${VERSION}/..."
GORELEASER_ARCHIVE="nex-engine_${OS}_${ARCH}.tar.gz"
mkdir -p "${SERVE_DIR}/v${VERSION}"
tar -czf "${SERVE_DIR}/v${VERSION}/${GORELEASER_ARCHIVE}" -C "${STAGE_DIR}" nex nexd
if command -v sha256sum >/dev/null 2>&1; then
  G_SHA256="$(sha256sum "${SERVE_DIR}/v${VERSION}/${GORELEASER_ARCHIVE}" | awk '{print $1}')"
else
  G_SHA256="$(shasum -a 256 "${SERVE_DIR}/v${VERSION}/${GORELEASER_ARCHIVE}" | awk '{print $1}')"
fi
echo "${G_SHA256}  ${GORELEASER_ARCHIVE}" > "${SERVE_DIR}/v${VERSION}/checksums.txt"

P_TOOL_CACHE="${WORK_DIR}/p_tool_cache"
P_GH_OUT="${WORK_DIR}/p_github_output"
P_LOG="${WORK_DIR}/p_install.log"
mkdir -p "${P_TOOL_CACHE}"
: > "${P_GH_OUT}"

RUNNER_TOOL_CACHE="${P_TOOL_CACHE}" \
GITHUB_OUTPUT="${P_GH_OUT}" \
BASE_URL="http://127.0.0.1:${PORT}" \
NEX_VERSION="v${VERSION}" \
VERIFY_CHECKSUM="true" \
ADD_TO_PATH="false" \
bash "${INSTALL_SH}" >"${P_LOG}" 2>&1

[[ -x "${P_TOOL_CACHE}/nex/${VERSION}/bin/nex" ]] || fail "Pinned install missing ${P_TOOL_CACHE}/nex/${VERSION}/bin/nex"
grep -Fxq "version=${VERSION}" "${P_GH_OUT}" || fail "Pinned GITHUB_OUTPUT missing unprefixed version=${VERSION}"
if grep -q "vv${VERSION}" "${P_LOG}"; then
  fail "Pinned install log contained double-v version string vv${VERSION}!"
fi
if grep -q "github.com/ABDULS21985/nex" "${P_LOG}"; then
  fail "Pinned install log referenced private GitHub fallback URL!"
fi

pass "Pinned NEX_VERSION=v${VERSION} resolved /v${VERSION}/${GORELEASER_ARCHIVE} cleanly"

# 7. Missing release fails cleanly without referencing vv... or private repo
echo "==> Step 7: Verifying missing release fails cleanly without private/vv fallback..."
M_TOOL_CACHE="${WORK_DIR}/m_tool_cache"
M_LOG="${WORK_DIR}/m_install.log"
mkdir -p "${M_TOOL_CACHE}"

set +e
RUNNER_TOOL_CACHE="${M_TOOL_CACHE}" \
BASE_URL="http://127.0.0.1:${PORT}" \
NEX_VERSION="v9.9.9-nonexistent" \
VERIFY_CHECKSUM="true" \
ADD_TO_PATH="false" \
bash "${INSTALL_SH}" >"${M_LOG}" 2>&1
M_RC=$?
set -e

if [[ "${M_RC}" -eq 0 ]]; then
  fail "install.sh unexpectedly succeeded for nonexistent version!"
fi
if grep -q "vv9.9.9-nonexistent" "${M_LOG}"; then
  fail "Missing-release log contained double-v!"
fi
if grep -q "github.com/ABDULS21985/nex" "${M_LOG}"; then
  fail "Missing-release log referenced private GitHub repo!"
fi

pass "Missing release failed cleanly (exit ${M_RC}) with no vv/private fallback"

# 8. Pinned SHA-256 verification (valid & mismatch fail-closed)
echo "==> Step 8: Verifying PINNED_SHA256 valid pass and mismatch fail-closed..."
PIN_CACHE="${WORK_DIR}/pin_cache"
PIN_GH_OUT="${WORK_DIR}/pin_gh_out"
mkdir -p "${PIN_CACHE}"
: > "${PIN_GH_OUT}"

RUNNER_TOOL_CACHE="${PIN_CACHE}" \
RUNNER_TEMP="${RUNNER_TMP}" \
GITHUB_OUTPUT="${PIN_GH_OUT}" \
BASE_URL="http://127.0.0.1:${PORT}" \
NEX_VERSION="v${VERSION}" \
PINNED_SHA256="$(printf '%s' "${G_SHA256}" | tr '[:lower:]' '[:upper:]')" \
VERIFY_CHECKSUM="false" \
CACHE_BUILDKIT="false" \
ADD_TO_PATH="false" \
bash "${INSTALL_SH}" >/dev/null 2>&1

[[ -x "${PIN_CACHE}/nex/${VERSION}/bin/nex" ]] || fail "Pinned SHA-256 valid install failed"
grep -Fxq "buildkit-cache-dir=" "${PIN_GH_OUT}" || fail "Expected empty buildkit-cache-dir when CACHE_BUILDKIT=false"

BAD_PIN_CACHE="${WORK_DIR}/bad_pin_cache"
mkdir -p "${BAD_PIN_CACHE}"
set +e
RUNNER_TOOL_CACHE="${BAD_PIN_CACHE}" \
BASE_URL="http://127.0.0.1:${PORT}" \
NEX_VERSION="v${VERSION}" \
PINNED_SHA256="1111111111111111111111111111111111111111111111111111111111111111" \
ADD_TO_PATH="false" \
bash "${INSTALL_SH}" >/dev/null 2>&1
BAD_PIN_RC=$?
set -e
[[ "${BAD_PIN_RC}" -ne 0 ]] || fail "PINNED_SHA256 mismatch unexpectedly succeeded!"
[[ ! -e "${BAD_PIN_CACHE}/nex/${VERSION}/bin/nex" ]] || fail "Binary installed despite PINNED_SHA256 mismatch!"

pass "PINNED_SHA256 valid install passed, CACHE_BUILDKIT=false emitted empty dir, mismatch rejected (exit ${BAD_PIN_RC})"

# 9. Cosign verification (valid bundle pass & tampered bundle fail-closed)
echo "==> Step 9: Verifying Sigstore/Cosign verification with stub cosign..."
FAKE_BIN="${WORK_DIR}/fake_bin"
mkdir -p "${FAKE_BIN}"
cat > "${FAKE_BIN}/cosign" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
bundle=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --bundle) bundle="$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [[ -n "${bundle}" ]] && grep -q "VALID_SIGSTORE_BUNDLE" "${bundle}"; then
  exit 0
fi
echo "cosign: invalid signature bundle" >&2
exit 1
EOF
chmod +x "${FAKE_BIN}/cosign"

echo "VALID_SIGSTORE_BUNDLE" > "${SERVE_DIR}/v${VERSION}/${GORELEASER_ARCHIVE}.sigstore.json"
COSIGN_CACHE="${WORK_DIR}/cosign_cache"
mkdir -p "${COSIGN_CACHE}"
PATH="${FAKE_BIN}:${PATH}" \
RUNNER_TOOL_CACHE="${COSIGN_CACHE}" \
RUNNER_TEMP="${RUNNER_TMP}" \
BASE_URL="http://127.0.0.1:${PORT}" \
NEX_VERSION="v${VERSION}" \
VERIFY_CHECKSUM="true" \
VERIFY_COSIGN="true" \
ADD_TO_PATH="false" \
bash "${INSTALL_SH}" >/dev/null 2>&1
[[ -x "${COSIGN_CACHE}/nex/${VERSION}/bin/nex" ]] || fail "Valid Cosign bundle install failed"

echo "TAMPERED_SIGSTORE_BUNDLE" > "${SERVE_DIR}/v${VERSION}/${GORELEASER_ARCHIVE}.sigstore.json"
BAD_COSIGN_CACHE="${WORK_DIR}/bad_cosign_cache"
mkdir -p "${BAD_COSIGN_CACHE}"
set +e
PATH="${FAKE_BIN}:${PATH}" \
RUNNER_TOOL_CACHE="${BAD_COSIGN_CACHE}" \
BASE_URL="http://127.0.0.1:${PORT}" \
NEX_VERSION="v${VERSION}" \
VERIFY_CHECKSUM="true" \
VERIFY_COSIGN="true" \
ADD_TO_PATH="false" \
bash "${INSTALL_SH}" >/dev/null 2>&1
BAD_COSIGN_RC=$?
set -e
[[ "${BAD_COSIGN_RC}" -ne 0 ]] || fail "Tampered Cosign bundle unexpectedly succeeded!"
[[ ! -e "${BAD_COSIGN_CACHE}/nex/${VERSION}/bin/nex" ]] || fail "Binary installed despite invalid Cosign bundle!"

pass "Cosign valid bundle passed and tampered bundle failed closed (exit ${BAD_COSIGN_RC})"
echo ""
echo "All setup-nex smoke tests passed!"
