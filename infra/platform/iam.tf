# Two roles, never one (CKV_AWS_249):
#   execution role - used by ECS itself to pull the image and ship logs
#   task role      - used by the application code (API: enqueue + DB sign-in)
# The worker has its own task role; the migration task has its own execution role,
# the only role allowed to read the database master secret.

data "aws_iam_policy_document" "ecs_tasks_trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }

    # Confused-deputy guard: only ECS acting for this account may assume the role.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:ecs:${var.region}:${data.aws_caller_identity.current.account_id}:*"]
    }
  }
}

resource "aws_iam_role" "task_execution" {
  name               = "${local.name}-task-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_trust.json
}

# Least-privilege replacement for the AWS-managed AmazonECSTaskExecutionRolePolicy,
# which allows pulling from any repository and writing to any log group.
data "aws_iam_policy_document" "task_execution" {
  statement {
    sid       = "EcrAuth"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"] # this API does not support resource-level permissions
  }

  statement {
    sid = "PullAppImage"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = [data.aws_ecr_repository.app.arn]
  }

  statement {
    sid     = "WriteAppLogs"
    actions = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = [
      "${aws_cloudwatch_log_group.api.arn}:*",
      "${aws_cloudwatch_log_group.worker.arn}:*",
    ]
  }
}

resource "aws_iam_role_policy" "task_execution" {
  name   = "pull-image-and-write-logs"
  role   = aws_iam_role.task_execution.id
  policy = data.aws_iam_policy_document.task_execution.json
}

resource "aws_iam_role" "task" {
  name               = "${local.name}-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_trust.json
}

# --- API task role: enqueue jobs and sign in to the database as shipsafe_app ---

data "aws_iam_policy_document" "api_task" {
  statement {
    sid       = "EnqueueJobs"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.jobs.arn]
  }

  statement {
    sid       = "DbSignInAsApp"
    actions   = ["rds-db:connect"]
    resources = [local.db_app_user_arn]
  }
}

resource "aws_iam_role_policy" "api_task" {
  name   = "enqueue-and-db-connect"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.api_task.json
}

# --- Worker task role: consume jobs and sign in to the database as shipsafe_app ---

resource "aws_iam_role" "worker" {
  name               = "${local.name}-worker"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_trust.json
}

data "aws_iam_policy_document" "worker_task" {
  statement {
    sid = "ConsumeJobs"
    actions = [
      "sqs:ReceiveMessage",
      "sqs:DeleteMessage",
      "sqs:ChangeMessageVisibility",
      "sqs:GetQueueAttributes",
    ]
    resources = [aws_sqs_queue.jobs.arn]
  }

  statement {
    sid       = "DbSignInAsApp"
    actions   = ["rds-db:connect"]
    resources = [local.db_app_user_arn]
  }
}

resource "aws_iam_role_policy" "worker_task" {
  name   = "consume-and-db-connect"
  role   = aws_iam_role.worker.id
  policy = data.aws_iam_policy_document.worker_task.json
}

# --- Migration execution role: the only role that can read the master secret ---

resource "aws_iam_role" "migrate_execution" {
  name               = "${local.name}-migrate-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_trust.json
}

data "aws_iam_policy_document" "migrate_execution" {
  statement {
    sid       = "EcrAuth"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"] # this API does not support resource-level permissions
  }

  statement {
    sid = "PullAppImage"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = [data.aws_ecr_repository.app.arn]
  }

  statement {
    sid       = "WriteMigrateLogs"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.migrate.arn}:*"]
  }

  # The secret is encrypted with the AWS-managed aws/secretsmanager key, so no
  # separate kms:Decrypt permission is needed.
  statement {
    sid       = "ReadDbMasterSecret"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [local.db_master_secret_arn]
  }
}

resource "aws_iam_role_policy" "migrate_execution" {
  name   = "pull-image-logs-and-master-secret"
  role   = aws_iam_role.migrate_execution.id
  policy = data.aws_iam_policy_document.migrate_execution.json
}
