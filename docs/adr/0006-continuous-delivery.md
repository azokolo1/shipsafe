# ADR-0006: Continuous delivery to an ephemeral platform

- **Status:** Accepted
- **Date:** 2026-11-28

## Context

Until M4, every release was manual: build and push from a laptop, edit `image_tag` in `infra/platform/terraform.tfvars`, `terraform apply`, then run the migration task by hand. M5 automates this from `main`.

Three facts shape the design:

- **The platform usually doesn't exist.** `infra/platform` is destroyed at the end of every session (ADR-0004, ADR-0005). The ECR repository, DNS and certificate (`infra/foundation`) are persistent.
- **Terraform owns the task definitions.** Each service runs the image digest Terraform resolved at apply time.
- **The migration must run before new code.** M4C showed what happens when the application starts against a schema it doesn't expect.

GitHub Actions already authenticates to AWS with OIDC through one read-only role, `shipsafe-gha-plan`. The repository is public, and this is a portfolio environment, not a commercial production workload.

## Decision 1: CI rolls the services; Terraform builds the platform

On a deploy, CI registers a new revision of each task definition (the current revision with only the image digest changed) and updates the services. Terraform will ignore `task_definition` on the two ECS services (M5C) and read the image for a fresh apply from the release parameter.

| Option | For | Against |
|---|---|---|
| **CI registers revisions and updates services (chosen)** | Narrow deploy role: ECS on named resources, `iam:PassRole` on four named roles, SSM read. Minutes per deploy. The standard ECS pattern. | Terraform no longer owns the *running* revision: a deliberate, documented boundary. |
| CI runs `terraform apply` with a new image | One source of truth | The CI role would need to create IAM roles, VPCs and RDS instances, plus state write access. A deploy could apply unrelated infrastructure changes. |

## Decision 2: release always, deploy only when the platform is up

Every merge to `main` produces a release: build, Trivy gate, push to ECR (immutable tag = short commit SHA), attest, and record the digest in the SSM parameter `/shipsafe/release/image-digest`. The deploy step checks whether the `shipsafe` cluster is active. If it isn't, it reports **"release recorded, not deployed"** and succeeds.

A fresh `terraform apply` of the platform reads the same parameter, so `terraform.tfvars` no longer carries an image tag, and each session starts on the latest release.

The parameter accepts only a well-formed digest (`allowed_pattern = ^sha256:[a-f0-9]{64}$`), enforced by SSM for every writer.

## Decision 3: an approval gate, enforced by AWS rather than by YAML

Deploy jobs run in the GitHub environment `platform`: required reviewer (the repository owner), usable from `main` only.

Two roles, each able to do one job:

| Role | Who can assume it (OIDC `sub`) | Can | Cannot |
|---|---|---|---|
| `shipsafe-gha-release` | `…:ref:refs/heads/main` | push to the `shipsafe` ECR repository; read and write the release parameter | touch ECS; delete images; write any other parameter or the Terraform state |
| `shipsafe-gha-deploy` | `…:environment:platform` | register revisions of the three `shipsafe-*` families; describe and update the two services; run the migration family in the `shipsafe` cluster only; pass the four task roles, to ECS only; read `/shipsafe/*` parameters and the migration logs | push or delete images; change the release record; touch anything outside ShipSafe |

The `sub` condition is the control. A job that declares `environment: platform` receives an `environment:platform` subject, and GitHub only starts that job after the environment's protection rules pass. A job that doesn't declare it, on any branch, is refused by STS. So **a compromised build step can publish an image but can't put it into service**, and editing the workflow file can't bypass the approval. Role ARNs are stored as repository variables: they aren't secrets, because the trust policy is what protects the roles.

`oidc-check` proves each role's allowed and refused actions, and that the deploy role is refused outside the environment.

Platform resources are destroyed between sessions, so the deploy policy refers to them by their fixed names. While the platform is down, those ARNs match nothing.

## Decision 4: provenance and SBOM as GitHub artifact attestations

The release job will attest build provenance and an SBOM for the pushed digest (Sigstore-signed, stored by GitHub, not pushed to ECR). The image in ECR stays a single manifest, avoiding the image-index problem from M3. The deploy job verifies the attestation for the exact digest and refuses to deploy an unattested image.

## Rule: migrations are backwards-compatible (expand, then contract)

The migration runs **before** the new revision rolls out, and a rollout keeps old tasks serving until new ones are healthy. For a while, old code runs against the new schema. So a migration may add tables, columns with defaults, or indexes. Removing or renaming something happens in a **later** release, once no running code uses it. A migration that breaks the previous release is a defect even if the new release works.

## Consequences

- Releasing costs nothing extra: GitHub-hosted runners are free for public repositories, a standard SSM parameter is free, and ECR keeps the 10 most recent images (lifecycle policy).
- Two persistent IAM roles that are inert while the platform is down.
- A deploy needs one click. That's intentional.
- Drift is explicit: after a deploy, the running revisions differ from what Terraform last applied. The next `terraform apply` will not roll them back, because it ignores `task_definition` on the services.

## Delivery

| PR | Scope |
|---|---|
| M5A | this ADR; the release and deploy roles (`infra/bootstrap/github_cd.tf`); the release parameter (`infra/foundation/release.tf`); the `platform` environment; `oidc-check` probes |
| M5B | release job: build, Trivy gate, push, attest, record the digest |
| M5C | platform reads the release parameter and ignores `task_definition`; deploy job: verify attestation, migrate, roll out, smoke test; live verification including a circuit-breaker rollback |
| M5D | close-out |

## Addendum (M5C implementation)

- **A gate before the approval.** `deploy-gate` uses the read-only plan role to check whether the `shipsafe` cluster is active and, if so, to verify the release's provenance and SBOM attestations again. Only then does the `deploy` job request approval. Without the gate, every merge made while the platform is down would leave a run waiting for a reviewer and block later runs on `main`.
- **What the deploy job checks** (`.github/scripts/deploy.sh`): the cluster is active; the digest is still the recorded release; the migration exits 0 (otherwise nothing is rolled); after the rollout, each service's PRIMARY deployment is the new revision with `rolloutState` COMPLETED. A circuit-breaker rollback also ends "stable", on the old revision, so stability alone is not success. Finally `/version` returns the release tag on 10 of 10 requests and an echo job completes.
- **Platform facts for the deploy role** come from two SSM parameters written by `infra/platform` (private subnets, migration security group), destroyed with it. The deploy role has no EC2 or state access.
- **Terraform ignores `task_definition` on both services**, and reads the image from the release parameter; `image_tag` is gone from `terraform.tfvars`.
- **Revisions registered by the deploy job outlive `terraform destroy`.** The session runbook deregisters them, and a leftover check confirms none remain `ACTIVE`.
