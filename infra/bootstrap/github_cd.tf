# M5: continuous delivery (ADR-0006). Two more GitHub Actions roles, each able to do one job.
#
#   shipsafe-gha-release - main branch only. Pushes images to the shipsafe ECR repository
#                          and records the released digest in one SSM parameter.
#   shipsafe-gha-deploy  - only jobs running in the GitHub environment "platform" (your
#                          approval, main only). Rolls the ECS services and runs the migration.
#
# Neither can do the other's job: a compromised build step can publish an image but cannot
# put it into service, and a deploy cannot change what was released.
#
# Platform resources are ephemeral, so they are referenced by their fixed names. When the
# platform is down these ARNs match nothing, and the policies grant nothing.

locals {
  account_id = data.aws_caller_identity.current.account_id
  ecs_prefix = "arn:aws:ecs:${var.region}:${local.account_id}"

  ecr_repository_arn     = "arn:aws:ecr:${var.region}:${local.account_id}:repository/shipsafe"
  release_parameter_arn  = "arn:aws:ssm:${var.region}:${local.account_id}:parameter/shipsafe/release/image-digest"
  shipsafe_parameter_arn = "arn:aws:ssm:${var.region}:${local.account_id}:parameter/shipsafe/*"

  cluster_arn        = "${local.ecs_prefix}:cluster/shipsafe"
  migrate_family_arn = "${local.ecs_prefix}:task-definition/shipsafe-migrate:*"
  task_family_arns   = [for f in ["shipsafe-api", "shipsafe-worker", "shipsafe-migrate"] : "${local.ecs_prefix}:task-definition/${f}:*"]
  service_arns = [
    "${local.ecs_prefix}:service/shipsafe/shipsafe-api",
    "${local.ecs_prefix}:service/shipsafe/shipsafe-worker",
  ]

  # The roles the task definitions name. ECS needs iam:PassRole on each one when a new
  # revision is registered or a task is run.
  task_role_arns = [
    "arn:aws:iam::${local.account_id}:role/shipsafe-task-execution",
    "arn:aws:iam::${local.account_id}:role/shipsafe-task",
    "arn:aws:iam::${local.account_id}:role/shipsafe-worker",
    "arn:aws:iam::${local.account_id}:role/shipsafe-migrate-execution",
  ]
}

# ---------------------------------------------------------------------------
# Trust policies: same OIDC provider and audience as the plan role, narrower sub
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "gha_release_trust" {
  statement {
    sid     = "GitHubActionsMainBranchOnly"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${local.github_sub_prefix}:ref:refs/heads/main"]
    }
  }
}

data "aws_iam_policy_document" "gha_deploy_trust" {
  statement {
    sid     = "GitHubActionsPlatformEnvironmentOnly"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # A job that declares `environment: platform` gets this sub instead of the branch one,
    # and GitHub only runs it after the environment's protection rules pass.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${local.github_sub_prefix}:environment:platform"]
    }
  }
}

# ---------------------------------------------------------------------------
# Release role: push to one repository, write one parameter
# ---------------------------------------------------------------------------

resource "aws_iam_role" "gha_release" {
  name                 = "shipsafe-gha-release"
  description          = "GitHub Actions (main only): push images to ECR and record the released digest"
  assume_role_policy   = data.aws_iam_policy_document.gha_release_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "gha_release" {
  statement {
    sid       = "EcrLogin"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"] # account-level API: has no resource type
    resources = ["*"]
  }

  statement {
    sid    = "PushToShipsafeRepository"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
      "ecr:DescribeImageScanFindings",
    ]
    resources = [local.ecr_repository_arn]
  }

  statement {
    sid       = "RecordReleasedDigest"
    effect    = "Allow"
    actions   = ["ssm:GetParameter", "ssm:PutParameter"]
    resources = [local.release_parameter_arn]
  }
}

resource "aws_iam_role_policy" "gha_release" {
  name   = "push-image-record-release"
  role   = aws_iam_role.gha_release.id
  policy = data.aws_iam_policy_document.gha_release.json
}

# ---------------------------------------------------------------------------
# Deploy role: new task-definition revisions, roll two services, run the migration
# ---------------------------------------------------------------------------

resource "aws_iam_role" "gha_deploy" {
  name                 = "shipsafe-gha-deploy"
  description          = "GitHub Actions (environment platform): migrate and roll the ShipSafe ECS services"
  assume_role_policy   = data.aws_iam_policy_document.gha_deploy_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "gha_deploy" {
  statement {
    sid       = "ReadShipsafeParameters"
    effect    = "Allow"
    actions   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:GetParametersByPath"]
    resources = [local.shipsafe_parameter_arn]
  }

  statement {
    sid       = "DescribeTaskDefinitions"
    effect    = "Allow"
    actions   = ["ecs:DescribeTaskDefinition"] # has no resource type
    resources = ["*"]
  }

  statement {
    sid       = "RegisterShipsafeRevisions"
    effect    = "Allow"
    actions   = ["ecs:RegisterTaskDefinition"]
    resources = local.task_family_arns
  }

  statement {
    sid       = "TagOnlyWhileRegistering"
    effect    = "Allow"
    actions   = ["ecs:TagResource"]
    resources = local.task_family_arns

    condition {
      test     = "StringEquals"
      variable = "ecs:CreateAction"
      values   = ["RegisterTaskDefinition"]
    }
  }

  statement {
    sid       = "RollShipsafeServices"
    effect    = "Allow"
    actions   = ["ecs:DescribeServices", "ecs:UpdateService"]
    resources = local.service_arns
  }

  statement {
    sid       = "IsPlatformUp"
    effect    = "Allow"
    actions   = ["ecs:DescribeClusters"]
    resources = [local.cluster_arn]
  }

  statement {
    sid       = "RunMigrationInShipsafeClusterOnly"
    effect    = "Allow"
    actions   = ["ecs:RunTask"]
    resources = [local.migrate_family_arn]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [local.cluster_arn]
    }
  }

  statement {
    sid       = "WatchShipsafeTasks"
    effect    = "Allow"
    actions   = ["ecs:DescribeTasks"]
    resources = ["${local.ecs_prefix}:task/shipsafe/*"]
  }

  statement {
    sid       = "PassTaskRolesToEcsOnly"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = local.task_role_arns

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  # Canary deploys (ADR-0008): the API service names an ECS infrastructure role that shifts
  # ALB traffic. Allowed in case UpdateService checks it; passable to ECS only.
  statement {
    sid       = "PassCanaryInfrastructureRoleToEcsOnly"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = ["arn:aws:iam::${local.account_id}:role/shipsafe-ecs-infrastructure-lb"]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs.amazonaws.com"]
    }
  }

  statement {
    sid       = "ReadMigrationLogs"
    effect    = "Allow"
    actions   = ["logs:GetLogEvents", "logs:FilterLogEvents"]
    resources = ["arn:aws:logs:${var.region}:${local.account_id}:log-group:/ecs/shipsafe/migrate:*"]
  }

  statement {
    sid       = "ConfirmImageExists"
    effect    = "Allow"
    actions   = ["ecr:DescribeImages"]
    resources = [local.ecr_repository_arn]
  }
}

resource "aws_iam_role_policy" "gha_deploy" {
  name   = "migrate-and-roll-services"
  role   = aws_iam_role.gha_deploy.id
  policy = data.aws_iam_policy_document.gha_deploy.json
}
