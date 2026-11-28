#!/usr/bin/env bash
# Install Trivy at a pinned version, checksum-verified, onto PATH (no third-party wrapper
# action: see the Trivy v0.69.4 compromise, CVE-2026-33634). Needs TRIVY_VERSION set.
set -euo pipefail
: "${TRIVY_VERSION:?TRIVY_VERSION must be set}"
cd "$RUNNER_TEMP"
base="https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_VERSION}"
curl -fsSLO "$base/trivy_${TRIVY_VERSION}_Linux-64bit.tar.gz"
curl -fsSLO "$base/trivy_${TRIVY_VERSION}_checksums.txt"
sha256sum --ignore-missing -c "trivy_${TRIVY_VERSION}_checksums.txt"
mkdir -p bin && tar -xzf "trivy_${TRIVY_VERSION}_Linux-64bit.tar.gz" -C bin trivy
echo "$RUNNER_TEMP/bin" >> "$GITHUB_PATH"
