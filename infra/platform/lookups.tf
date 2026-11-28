# Persistent resources owned by infra/foundation, looked up by name rather than
# read from its state file: the stacks stay decoupled, and a missing dependency
# fails the plan with a clear error instead of at apply time.

data "aws_caller_identity" "current" {}

data "aws_route53_zone" "shipsafe" {
  name         = var.domain_name
  private_zone = false
}

data "aws_acm_certificate" "shipsafe" {
  domain      = var.domain_name
  statuses    = ["ISSUED"]
  most_recent = true
}

data "aws_ecr_repository" "app" {
  name = var.ecr_repository_name
}

# The latest release (ADR-0006): written by the release job only after the image's
# provenance and SBOM attestations verified. A fresh session starts on it, so
# terraform.tfvars carries no image tag.
data "aws_ssm_parameter" "release_image_digest" {
  name = "/shipsafe/release/image-digest"
}

# Fails the plan if the recorded digest is not in ECR. This digest is what ECS runs,
# so a task can never run a different image than the one that was released.
data "aws_ecr_image" "app" {
  repository_name = data.aws_ecr_repository.app.name
  image_digest    = data.aws_ssm_parameter.release_image_digest.insecure_value
}
