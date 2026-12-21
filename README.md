# Setup Nex Engine (`veyndnex/setup-nex`)

A GitHub Action to install the [Nex Engine](https://veyndnex.com) CLI (`nex`) and optional daemon (`nexd`) on **Linux**, **macOS**, and **Windows** runners with built-in SHA-256 checksum verification.

## Quick Start

```yaml
name: Nex CI

on: [push, pull_request]

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Setup Nex Engine
        uses: veyndnex/setup-nex@v1

      - name: Verify installation
        run: nex --version
```

## Inputs

| Input | Description | Required | Default |
| --- | --- | --- | --- |
| `version` | Version of Nex Engine to install (e.g., `0.9.0-beta.1` or `latest`). | No | `latest` |
| `base-url` | Base download URL for Nex Engine release artifacts. | No | `https://veyndnex.com/downloads` |
| `verify-checksum` | Verify SHA-256 checksum of the downloaded archive against `checksums.txt`. Fails closed on mismatch. | No | `true` |
| `start-daemon` | Start the Nex Engine daemon (`nexd`) in the background (Linux runners only). | No | `false` |
| `daemon-socket` | Unix domain socket path for `nexd` when `start-daemon: true`. | No | `/run/nex/nexd.sock` |
| `add-to-path` | Add the installed `bin` directory to `GITHUB_PATH`. | No | `true` |

## Outputs

| Output | Description |
| --- | --- |
| `version` | Resolved Nex Engine version that was installed (e.g., `0.9.0-beta.1`). |
| `nex-path` | Full path to the installed `nex` binary. |
| `nexd-path` | Full path to the installed `nexd` binary (empty if not present in the release archive). |

## Cross-Platform Matrix Example

```yaml
name: Cross-Platform Matrix

on: [push, pull_request]

jobs:
  test:
    strategy:
      fail-fast: false
      matrix:
        os: [ubuntu-latest, macos-latest, windows-latest]
    runs-on: ${{ matrix.os }}
    steps:
      - uses: actions/checkout@v4

      - name: Setup Nex Engine
        id: nex
        uses: veyndnex/setup-nex@v1
        with:
          version: "0.9.0-beta.1"

      - name: Check Nex CLI
        run: |
          echo "Installed Nex ${{ steps.nex.outputs.version }}"
          nex --version
```

## CI Sandbox Example (`start-daemon: true`)

On Linux runners, you can start `nexd` automatically so subsequent workflow steps can execute isolated sandbox workloads against the local daemon socket:

```yaml
name: Sandbox Integration Tests

on: [push, pull_request]

jobs:
  sandbox-test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Setup Nex Engine with daemon
        id: nex
        uses: veyndnex/setup-nex@v1
        with:
          version: "latest"
          start-daemon: "true"
          daemon-socket: "/run/nex/nexd.sock"

      - name: Run tests inside Nex sandbox
        env:
          NEX_SOCKET: /run/nex/nexd.sock
        run: |
          nex --version
          nex status
```

## Security & Checksum Verification

By default (`verify-checksum: "true"`), the action downloads `checksums.txt` alongside the release archive and verifies the SHA-256 digest before extracting any binaries (`sha256sum` on Linux, `shasum -a 256` on macOS, `Get-FileHash -Algorithm SHA256` on Windows). If `checksums.txt` is unreachable, missing an entry for the target archive, or does not match the downloaded file, installation **fails closed** with a non-zero exit code.

## Local Testing

Run the included end-to-end smoke test (validates `action.yml`, serves mock release artifacts over localhost, verifies installation and outputs, and confirms checksum tampering fails closed):

```bash
bash tests/test_action.sh
```

## Publishing to the GitHub Actions Marketplace

To publish this directory as the standalone `veyndnex/setup-nex` repository:

1. Create a public GitHub repository named `veyndnex/setup-nex` and copy the contents of `adapters/setup-nex/` to the repository root (`action.yml`, `scripts/`, `tests/`, `README.md`, and a `LICENSE` file).
2. Run the smoke test in CI (or locally via `bash tests/test_action.sh`) to verify `action.yml` and installer scripts.
3. Tag a semantic release and maintain the floating major version tag (`v1`):

   ```bash
   git tag -a v1.0.0 -m "Release v1.0.0"
   git tag -fa v1 -m "Update v1 major tag to v1.0.0"
   git push origin main v1.0.0
   git push origin v1 --force
   ```

4. In GitHub, go to **Releases → Draft a new release**, select tag `v1.0.0`, check **"Publish this Action to the GitHub Marketplace"**, select primary/secondary categories (e.g., *Continuous integration*, *Deployment*), and click **Publish release**.
