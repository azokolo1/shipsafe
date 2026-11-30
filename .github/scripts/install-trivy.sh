#!/usr/bin/env bash
# Install Trivy at a pinned version, checksum-verified, onto PATH (no third-party wrapper
# action: see the Trivy v0.69.4 compromise, CVE-2026-33634). Needs TRIVY_VERSION set.
# Downloads retry: a transient GitHub release-download error (HTTP 618) failed one release
# (M7B); the checksum check below still guards integrity.
set -euo pipefail
: "${TRIVY_VERSION:?TRIVY_VERSION must be set}"
cd "$RUNNER_TEMP"
base="https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_VERSION}"
curl -fsSLO --retry 3 --retry-all-errors --connect-timeout 10 "$base/trivy_${TRIVY_VERSION}_Linux-64bit.tar.gz"
curl -fsSLO --retry 3 --retry-all-errors --connect-timeout 10 "$base/trivy_${TRIVY_VERSION}_checksums.txt"
sha256sum --ignore-missing -c "trivy_${TRIVY_VERSION}_checksums.txt"
mkdir -p bin && tar -xzf "trivy_${TRIVY_VERSION}_Linux-64bit.tar.gz" -C bin trivy
echo "$RUNNER_TEMP/bin" >> "$GITHUB_PATH"
