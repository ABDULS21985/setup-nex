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

for inp in ("version", "base-url", "verify-checksum", "start-daemon", "daemon-socket", "add-to-path"):
    assert inp in data.get("inputs", {}), f"Missing input: {inp}"

for out in ("version", "nex-path", "nexd-path"):
    assert out in data.get("outputs", {}), f"Missing output: {out}"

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
mkdir -p "${TOOL_CACHE}"
: > "${GH_PATH}"
: > "${GH_OUT}"

RUNNER_TOOL_CACHE="${TOOL_CACHE}" \
GITHUB_PATH="${GH_PATH}" \
GITHUB_OUTPUT="${GH_OUT}" \
BASE_URL="http://127.0.0.1:${PORT}" \
NEX_VERSION="latest" \
VERIFY_CHECKSUM="true" \
ADD_TO_PATH="true" \
bash "${INSTALL_SH}"

EXPECTED_BIN_DIR="${TOOL_CACHE}/nex/${VERSION}/bin"
EXPECTED_NEX="${EXPECTED_BIN_DIR}/nex"
EXPECTED_NEXD="${EXPECTED_BIN_DIR}/nexd"

[[ -x "${EXPECTED_NEX}" ]] || fail "Expected executable ${EXPECTED_NEX} not found"
[[ -x "${EXPECTED_NEXD}" ]] || fail "Expected executable ${EXPECTED_NEXD} not found"

NEX_VER_OUT="$("${EXPECTED_NEX}" --version)"
[[ "${NEX_VER_OUT}" == *"${VERSION}"* ]] || fail "Unexpected nex --version output: ${NEX_VER_OUT}"

grep -Fxq "${EXPECTED_BIN_DIR}" "${GH_PATH}" || fail "GITHUB_PATH missing ${EXPECTED_BIN_DIR}"
grep -Fxq "version=${VERSION}" "${GH_OUT}" || fail "GITHUB_OUTPUT missing version=${VERSION}"
grep -Fxq "nex-path=${EXPECTED_NEX}" "${GH_OUT}" || fail "GITHUB_OUTPUT missing nex-path=${EXPECTED_NEX}"
grep -Fxq "nexd-path=${EXPECTED_NEXD}" "${GH_OUT}" || fail "GITHUB_OUTPUT missing nexd-path=${EXPECTED_NEXD}"

pass "Valid installation succeeded, nex --version='${NEX_VER_OUT}', GITHUB_PATH & GITHUB_OUTPUT verified"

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
echo ""
echo "All setup-nex smoke tests passed!"
