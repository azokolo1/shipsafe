# Worker service and one-off migration task (ADR-0005). Same image as the API,
# different command. Each has its own security group, log group and roles.

resource "aws_cloudwatch_log_group" "worker" {
  #checkov:skip=CKV_AWS_158:Default CloudWatch Logs encryption; a CMK for short-lived demo logs is evaluated in M6.
  #checkov:skip=CKV_AWS_338:7-day retention is deliberate: the stack is destroyed every session (ADR-0004).
  name              = "/ecs/${local.name}/worker"
  retention_in_days = var.log_retention_days
}

resource "aws_cloudwatch_log_group" "migrate" {
  #checkov:skip=CKV_AWS_158:Default CloudWatch Logs encryption; a CMK for short-lived demo logs is evaluated in M6.
  #checkov:skip=CKV_AWS_338:7-day retention is deliberate: the stack is destroyed every session (ADR-0004).
  name              = "/ecs/${local.name}/migrate"
  retention_in_days = var.log_retention_days
}

# --- Worker ------------------------------------------------------------------

resource "aws_ecs_task_definition" "worker" {
  family                   = "${local.name}-worker"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.task_execution.arn
  task_role_arn            = aws_iam_role.worker.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    merge(local.container_hardening, {
      name      = "worker"
      image     = "${data.aws_ecr_repository.app.repository_url}@${data.aws_ecr_image.app.image_digest}"
      essential = true
      command   = ["python", "-m", "shipsafe.worker"]

      environment = concat([{ name = "SERVICE_NAME", value = local.name }], local.app_environment)

      # SIGTERM lets the worker finish its current job; ECS waits this long before SIGKILL.
      stopTimeout = 30

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.worker.name
          awslogs-region        = var.region
          awslogs-stream-prefix = "worker"
        }
      }
    })
  ])
}

resource "aws_ecs_service" "worker" {
  name            = "${local.name}-worker"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.worker.arn
  desired_count   = var.worker_desired_count
  launch_type     = "FARGATE"

  deployment_minimum_healthy_percent = 0 # a worker has no traffic to protect; old one may stop first
  deployment_maximum_percent         = 200

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = [for s in aws_subnet.private : s.id]
    security_groups  = [aws_security_group.worker.id]
    assign_public_ip = false
  }

  enable_execute_command = false
  propagate_tags         = "SERVICE"
  wait_for_steady_state  = true

  # After the first apply, the deploy job (ADR-0006) rolls new task-definition revisions.
  # Terraform must not roll them back to the revision it last applied.
  lifecycle {
    ignore_changes = [task_definition]
  }
}

# --- Migration task (run on demand with aws ecs run-task) ----------------------

resource "aws_ecs_task_definition" "migrate" {
  family                   = "${local.name}-migrate"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.migrate_execution.arn # the only role that can read the master secret

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    merge(local.container_hardening, {
      name      = "migrate"
      image     = "${data.aws_ecr_repository.app.repository_url}@${data.aws_ecr_image.app.image_digest}"
      essential = true
      command   = ["python", "-m", "shipsafe.migrate"]

      environment = [
        { name = "SERVICE_NAME", value = local.name },
        { name = "DB_HOST", value = aws_db_instance.main.address },
        { name = "DB_PORT", value = tostring(aws_db_instance.main.port) },
        { name = "DB_NAME", value = "shipsafe" },
        { name = "DB_USER", value = "shipsafe_admin" },
        { name = "DB_AUTH", value = "password" },
        { name = "DB_SSLMODE", value = "verify-full" },
        { name = "DB_SSLROOTCERT", value = "/app/certs/rds-ca-eu-west-2-bundle.pem" },
        { name = "LOG_LEVEL", value = "INFO" },
      ]

      # Injected by ECS from Secrets Manager at start-up: never in Terraform state or the task definition.
      secrets = [{ name = "DB_PASSWORD", valueFrom = "${local.db_master_secret_arn}:password::" }]

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.migrate.name
          awslogs-region        = var.region
          awslogs-stream-prefix = "migrate"
        }
      }
    })
  ])
}
