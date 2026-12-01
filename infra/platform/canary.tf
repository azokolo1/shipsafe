# Canary deployments for the API (ADR-0008): two target groups, a production listener rule
# whose weights ECS shifts, the role ECS uses to shift them, and the rollback alarms.

resource "aws_lb_target_group" "api_alt" {
  #checkov:skip=CKV_AWS_378:TLS terminates at the ALB; ALB-to-task traffic stays inside the VPC and is limited to the ALB security group.
  name                 = "${local.name}-api-alt"
  target_type          = "ip"
  protocol             = "HTTP"
  port                 = var.container_port
  vpc_id               = aws_vpc.main.id
  deregistration_delay = 30

  health_check {
    path                = "/readyz"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  tags = { Name = "${local.name}-api-alt" }
}

# All production traffic. Starts at 100/0; during a canary ECS sets, for example, 90/10,
# then 0/100, and the next deploy goes the other way. Terraform must leave the weights alone.
resource "aws_lb_listener_rule" "api" {
  listener_arn = aws_lb_listener.https.arn
  priority     = 100

  action {
    type = "forward"

    forward {
      target_group {
        arn    = aws_lb_target_group.api.arn
        weight = 100
      }

      target_group {
        arn    = aws_lb_target_group.api_alt.arn
        weight = 0
      }
    }
  }

  condition {
    path_pattern {
      values = ["/*"]
    }
  }

  lifecycle {
    ignore_changes = [action]
  }
}

# The role ECS assumes to change the listener rule's weights. Trust policy as documented
# by AWS for the ECS infrastructure role; permissions from the AWS-managed policy.
data "aws_iam_policy_document" "ecs_infrastructure_trust" {
  statement {
    sid     = "AllowAccessToECSForInfrastructureManagement"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ecs_infrastructure_lb" {
  name               = "${local.name}-ecs-infrastructure-lb"
  description        = "Lets ECS shift ALB traffic between the API target groups during canary deploys"
  assume_role_policy = data.aws_iam_policy_document.ecs_infrastructure_trust.json
}

resource "aws_iam_role_policy_attachment" "ecs_infrastructure_lb" {
  role       = aws_iam_role.ecs_infrastructure_lb.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonECSInfrastructureRolePolicyForLoadBalancers"
}

# Rollback alarms, per target group: with 10% of traffic on the canary, its errors are
# diluted tenfold in load-balancer-wide totals (M6). Which group serves production swaps
# with every deploy (and ECS already moved it to api-alt when it created the service, M7D),
# so both are watched, and each alarm is named after its target group, not a role.
locals {
  canary_target_groups = {
    "api"     = aws_lb_target_group.api
    "api-alt" = aws_lb_target_group.api_alt
  }

  canary_alarms = merge(
    { for k, tg in local.canary_target_groups : "${k}-5xx" => {
      target_group = tg
      description  = "API 5xx from target group ${tg.name} (3 or more in a minute). Rolls back a canary deploy."
      metric       = "HTTPCode_Target_5XX_Count"
      statistic    = "Sum"
      extended     = null
      threshold    = 3
      operator     = "GreaterThanOrEqualToThreshold"
      periods      = 1
    } },
    { for k, tg in local.canary_target_groups : "${k}-p95" => {
      target_group = tg
      description  = "API p95 response time from target group ${tg.name} above 1 s for 2 minutes. Rolls back a canary deploy."
      metric       = "TargetResponseTime"
      statistic    = null
      extended     = "p95"
      threshold    = 1
      operator     = "GreaterThanThreshold"
      periods      = 2
    } },
  )
}

resource "aws_cloudwatch_metric_alarm" "canary" {
  for_each = local.canary_alarms

  alarm_name          = "${local.name}-tg-${each.key}"
  alarm_description   = each.value.description
  namespace           = "AWS/ApplicationELB"
  metric_name         = each.value.metric
  statistic           = each.value.statistic
  extended_statistic  = each.value.extended
  period              = 60
  evaluation_periods  = each.value.periods
  threshold           = each.value.threshold
  comparison_operator = each.value.operator
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions

  dimensions = {
    LoadBalancer = aws_lb.main.arn_suffix
    TargetGroup  = each.value.target_group.arn_suffix
  }
}
