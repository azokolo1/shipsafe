resource "aws_cloudwatch_log_group" "api" {
  #checkov:skip=CKV_AWS_158:Default CloudWatch Logs encryption; a CMK for short-lived demo logs is evaluated in M6.
  #checkov:skip=CKV_AWS_338:7-day retention is deliberate: the stack is destroyed every session (ADR-0004).
  name              = "/ecs/${local.name}/api"
  retention_in_days = var.log_retention_days
}

resource "aws_ecs_cluster" "main" {
  #checkov:skip=CKV_AWS_65:Container Insights adds per-metric charges; observability is designed in M6.
  name = local.name
}

resource "aws_ecs_task_definition" "api" {
  family                   = "${local.name}-api"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.task_execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([
    {
      name      = "api"
      image     = "${data.aws_ecr_repository.app.repository_url}@${data.aws_ecr_image.app.image_digest}"
      essential = true
      user      = "10001:10001"

      portMappings = [{ containerPort = var.container_port, protocol = "tcp" }]

      environment = concat([{ name = "SERVICE_NAME", value = "${local.name}-api" }], local.app_environment)

      # Same hardening the CI smoke test proves: read-only root, no capabilities.
      readonlyRootFilesystem = true
      linuxParameters        = { capabilities = { drop = ["ALL"] } }

      # Liveness only (/healthz). Readiness is the ALB's job (/readyz).
      healthCheck = {
        command     = ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${var.container_port}/healthz', timeout=2)"]
        interval    = 15
        timeout     = 5
        retries     = 3
        startPeriod = 10
      }

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          awslogs-group         = aws_cloudwatch_log_group.api.name
          awslogs-region        = var.region
          awslogs-stream-prefix = "api"
        }
      }
    }
  ])
}

resource "aws_ecs_service" "api" {
  name            = "${local.name}-api"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.api.arn
  desired_count   = var.desired_count
  launch_type     = "FARGATE"

  # Canary deploy (ADR-0008): the new version gets a share of traffic for a bake period,
  # then all of it, then a final bake before the old version stops. A rollback alarm in
  # ALARM at any point sends traffic back; tasks that never start trip the circuit breaker.
  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  health_check_grace_period_seconds  = 30

  deployment_configuration {
    strategy             = "CANARY"
    bake_time_in_minutes = var.canary_final_bake_minutes

    canary_configuration {
      canary_percent              = var.canary_percent
      canary_bake_time_in_minutes = var.canary_bake_minutes
    }
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  alarms {
    enable      = true
    rollback    = true
    alarm_names = [for a in aws_cloudwatch_metric_alarm.canary : a.alarm_name]
  }

  network_configuration {
    subnets          = [for s in aws_subnet.private : s.id]
    security_groups  = [aws_security_group.tasks.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.api.arn
    container_name   = "api"
    container_port   = var.container_port

    advanced_configuration {
      alternate_target_group_arn = aws_lb_target_group.api_alt.arn
      production_listener_rule   = aws_lb_listener_rule.api.arn
      role_arn                   = aws_iam_role.ecs_infrastructure_lb.arn
    }
  }

  availability_zone_rebalancing = "ENABLED"
  enable_execute_command        = false
  propagate_tags                = "SERVICE"
  wait_for_steady_state         = true

  # The target groups must be routed by the listener rule, and ECS must be able to assume
  # its load-balancer role, before the service can register tasks.
  depends_on = [aws_lb_listener_rule.api, aws_iam_role_policy_attachment.ecs_infrastructure_lb]

  # After the first apply, the deploy job (ADR-0006) rolls new task-definition revisions,
  # and each canary deploy swaps which target group serves production (ADR-0008).
  # Terraform must not undo either.
  lifecycle {
    ignore_changes = [task_definition, load_balancer]
  }
}
