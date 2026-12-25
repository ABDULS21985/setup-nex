# Setup Nex Engine (`veyndnex/setup-nex@v1`)

Official GitHub Action to install the [Nex Engine](https://veyndnex.com) CLI (`nex`) and daemon (`nexd`) on **Linux**, **macOS**, and **Windows** runners with **SHA-256 + Sigstore/Cosign verification**, optional **`--docker-socket` compatibility**, and **BuildKit caching**.

## 2-Line Drop-In Replacement for Docker Buildx

Replace `docker/setup-buildx-action` and `docker/build-push-action` in two lines:

```yaml
- uses: veyndnex/setup-nex@v1
- run: nex build -t ghcr.io/org/app:${{ github.sha }} .
```

With Docker compatibility socket enabled (for existing scripts or CI steps that invoke `docker build`):

```yaml
- uses: veyndnex/setup-nex@v1
  with:
    docker-sock: "true"
- run: docker build -t ghcr.io/org/app:${{ github.sha }} .
```

> **Note:** On Linux runners, `start-daemon` defaults to `"true"`, launching `nexd` on `/run/nex/nexd.sock` inside the isolated `ci` namespace and configuring `NEX_BUILDKIT_CACHE_DIR` automatically.

## Quick Start

```yaml
name: Nex CI

on: [push, pull_request]

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0

      - name: Setup Nex Engine
        id: nex
        uses: veyndnex/setup-nex@v1

      - name: Build and verify
        run: |
          nex --version
          echo "Socket: ${{ steps.nex.outputs.socket-path }}"
          echo "BuildKit cache: ${{ steps.nex.outputs.buildkit-cache-dir }}"
```

## Inputs

| Input | Description | Required | Default |
| --- | --- | --- | --- |
| `version` | Version of Nex Engine to install (e.g., `0.9.0-beta.1` or `latest`). | No | `latest` |
| `base-url` | Base download URL for Nex Engine release artifacts. | No | `https://veyndnex.com/downloads` |
| `sha256` | Optional pinned SHA-256 digest (64 hex chars) for the downloaded archive. Fails closed on mismatch. | No | `""` |
| `verify-checksum` | Verify SHA-256 checksum of the downloaded archive against `checksums.txt`. Fails closed on mismatch. | No | `true` |
| `verify-cosign` | Verify Sigstore/Cosign keyless signature bundle (`*.sigstore.json`) when `cosign` and the bundle are available. Fails closed on invalid signature. | No | `true` |
| `docker-sock` | Pass `--docker-socket` when starting `nexd` (`true` uses `/var/run/docker.sock`, or provide a custom Unix socket path; `false` disables). | No | `false` |
| `cache-buildkit` | Create and export `NEX_BUILDKIT_CACHE_DIR` and the `buildkit-cache-dir` output for BuildKit layer caching. | No | `true` |
| `start-daemon` | Start the Nex Engine daemon (`nexd`) in the background (Linux runners only). | No | `true` |
| `namespace` | Default tenant isolation namespace passed to `nexd --default-namespace` and exported as `NEX_NAMESPACE`. | No | `ci` |
| `daemon-socket` | Unix domain socket path for `nexd` when `start-daemon: true`. | No | `/run/nex/nexd.sock` |
| `add-to-path` | Add the installed `bin` directory to `GITHUB_PATH`. | No | `true` |

## Outputs

| Output | Description |
| --- | --- |
| `version` | Resolved Nex Engine version that was installed (e.g., `0.9.0-beta.1`). |
| `nex-version` | Resolved Nex Engine version that was installed (alias of `version`). |
| `nex-path` | Full path to the installed `nex` binary. |
| `nexd-path` | Full path to the installed `nexd` binary (empty if not present in the release archive). |
| `socket-path` | Unix domain socket path where `nexd` is listening (empty if daemon was not started). |
| `buildkit-cache-dir` | Configured BuildKit cache directory path (empty if `cache-buildkit` is `false`). |

## Pinned Verification & Docker Socket Example

```yaml
name: Verified CI Build

on: [push, pull_request]

jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0

      - name: Setup Nex Engine
        id: nex
        uses: veyndnex/setup-nex@v1
        with:
          version: "0.9.0-beta.1"
          sha256: "<64-char-hex-sha256-of-release-archive>"
          verify-cosign: "true"
          docker-sock: "true"
          cache-buildkit: "true"
          namespace: "ci"

      - name: Build image
        run: docker build -t ghcr.io/org/service:${{ github.sha }} .
```

## Security: SHA-256 & Cosign Verification

- **SHA-256 verification (`sha256` / `verify-checksum: "true"`):** When `sha256` is supplied, the downloaded archive is checked strictly against that 64-character hex digest before extraction (fails closed on mismatch or malformed digest). Otherwise, when `verify-checksum: "true"`, `checksums.txt` is fetched alongside the archive and verified via `sha256sum` / `shasum -a 256` (Linux/macOS) or `Get-FileHash -Algorithm SHA256` (Windows).
- **Sigstore/Cosign verification (`verify-cosign: "true"`):** When `cosign` is installed on the runner and a keyless Sigstore bundle (`<archive>.sigstore.json` or `checksums.txt.sigstore.json`) is hosted alongside the release, the action runs `cosign verify-blob` against `https://token.actions.githubusercontent.com` and fails closed on signature mismatch. If `cosign` or the bundle is unavailable, verification falls back to strict SHA-256 checking with a clear log notice.

## BuildKit Caching

When `cache-buildkit: "true"` (default), the action creates a dedicated BuildKit cache directory, exports `NEX_BUILDKIT_CACHE_DIR` to `GITHUB_ENV`, and exposes the path via `steps.<id>.outputs.buildkit-cache-dir`. To avoid unpinned third-party action tags, `setup-nex` does not invoke an unpinned `actions/cache` step internally; if you want cross-run cache persistence, pass `steps.<id>.outputs.buildkit-cache-dir` to your organization's SHA-pinned `actions/cache` step.

## Local Testing

Run the end-to-end smoke test (validates `action.yml`, tests `latest` and pinned installs, checks SHA-256 and Cosign verification fail-closed behavior, and verifies BuildKit cache and outputs):

```bash
bash tests/test_action.sh
```

## Publishing to the GitHub Actions Marketplace

1. Create a public GitHub repository named `veyndnex/setup-nex` and copy the contents of `adapters/setup-nex/` to the repository root (`action.yml`, `scripts/`, `tests/`, `README.md`, and `LICENSE`).
2. Run `bash tests/test_action.sh` to verify `action.yml` and installer scripts.
3. Tag a semantic release and maintain the floating major version tag (`v1`):

   ```bash
   git tag -a v1.0.0 -m "Release v1.0.0"
   git tag -fa v1 -m "Update v1 major tag to v1.0.0"
   git push origin main v1.0.0
   git push origin v1 --force
   ```

4. Draft a GitHub Release for `v1.0.0`, enable **"Publish this Action to the GitHub Marketplace"**, and publish.
