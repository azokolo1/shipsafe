# Maintenance after a month away (2026-11-28)

## The vulnerability gate turned `main` red with no code change

After Dependabot PR #20 merged, the push run on `main` failed at the Trivy gate. The image was the same as in October; what changed was the vulnerability database.

| Package | CVE | Installed | Fixed in |
|---|---|---|---|
| `apt`, `libapt-pkg7.0` | CVE-2026-109518 (HIGH) | 3.0.3 | 3.0.4 |
| `zlib1g` | CVE-2026-85091 (HIGH) | 1:1.3.dfsg+really1.3.1-1+b1 | ...+deb13u1 |
| `libzstd1` | CVE-2026-124851 (HIGH) | 1.5.7+dfsg-1 | 1.5.7+dfsg-1+deb13u1 |

All Python packages: 0. Package versions compared across base-image digests with `dpkg-query`:

| Digest | apt | zlib1g | libzstd1 |
|---|---|---|---|
| `a6e34c5` (main) | 3.0.3 | unfixed | unfixed |
| `5e2bdb1` (Dependabot PR #22) | 3.0.4 | unfixed | unfixed |
| `191083cd` (latest, Debian 13.8) | 3.0.4 | fixed | unfixed |

Fix (PR #23): base image `191083cd` in both stages, plus a temporary exact-version upgrade of `libzstd1` from `trixie-security` in the runtime stage, with a comment to remove it once the base image ships the fix. PR #22 was closed as superseded. Image size 81.2 MB to 81.6 MB.

## A moderate vulnerability through a transitive dependency

Dependabot alert #2: `opentelemetry-api` <= 1.45.1, quadratic-time `traceparent` parsing (GHSA-mf5v-w3w3-f6cg). It reached the image through FastAPI (`uv tree --invert`). Below the gate's threshold (MEDIUM), fixed anyway with a lockfile-only bump to 1.45.2 (PR #24).

## Dependabot PRs

| PR | Change | Outcome |
|---|---|---|
| #20 | `setup-uv` v10.3.2, `upload-sarif` v4.39.1 (SHA-pinned) | merged |
| #21 | Python group. After `@dependabot rebase`, the lockfile held newer versions than the PR text listed (fastapi 0.165.0, boto3 1.44.11, psycopg 3.3.9, ruff 0.17.6): what CI tested is what merged | merged |
| #22 | base image digest | closed, superseded by #23 |

## The last unpinned build input

`# syntax=docker/dockerfile:1` resolved to a different frontend (`sha256:572cebbc...`) than in October (`sha256:4edf897a...`). Pinned by digest in PR #25. Whether Dependabot updates this directive is not yet known; if not, it is a manual check in the M10 dependency review.
