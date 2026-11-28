# The released image (ADR-0006). The release workflow writes the digest of every image it
# publishes; the deploy workflow and a fresh `terraform apply` of infra/platform read it.
# Persistent, so a new session starts on the last release without editing terraform.tfvars.
resource "aws_ssm_parameter" "release_image_digest" {
  #checkov:skip=CKV2_AWS_34:An image digest is public information (the repository and its images are public); encrypting it protects nothing.
  name        = "/shipsafe/release/image-digest"
  description = "Digest of the latest released ShipSafe image. Written by the release workflow."
  type        = "String"
  tier        = "Standard"

  # Rejected by SSM itself, for any writer: only a well-formed digest can be stored.
  allowed_pattern = "^sha256:[a-f0-9]{64}$"

  # Seed: a33cccf, the last image verified in AWS (M4D). From then on the release
  # workflow owns the value, so Terraform ignores it.
  value = "sha256:4b1be7f2dbe7f07caf40c20f9dbb236065a9c3e1fc924fe18e7808b5a6ee2359"

  lifecycle {
    ignore_changes = [value]
  }
}
