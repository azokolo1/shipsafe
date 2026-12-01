# M6 (ADR-0007): metric filters, alarms and a dashboard. Ephemeral, like everything in this
# stack: they describe resources that only exist during a session. Alerts go to the
# persistent SNS topic in infra/bootstrap.

data "aws_sns_topic" "alerts" {
  name = "shipsafe-alerts"
}

locals {
  alarm_actions = [data.aws_sns_topic.alerts.arn]
  alb_dimensions = {
    LoadBalancer = aws_lb.main.arn_suffix
  }
  target_group_dimensions = {
    LoadBalancer = aws_lb.main.arn_suffix
    TargetGroup  = aws_lb_target_group.api.arn_suffix
  }

  # SLO (ADR-0007): 99.5% of requests succeed, so the error budget is 0.5%. "Fast burn" is
  # spending it 14.4x faster than sustainable: 0.5% x 14.4 = an error rate of 7.2%.
  slo_fast_burn_threshold_pct = 7.2
}

# --- Application events from the JSON logs, as metrics --------------------------------

resource "aws_cloudwatch_log_metric_filter" "db_pool_failed" {
  for_each = {
    api    = aws_cloudwatch_log_group.api.name
    worker = aws_cloudwatch_log_group.worker.name
  }

  name           = "${local.name}-${each.key}-db-pool-failed"
  log_group_name = each.value
  pattern        = "{ $.event = \"db_pool_failed\" }"

  metric_transformation {
    name      = "DbPoolFailed"
    namespace = "ShipSafe"
    value     = "1"
    unit      = "Count"
  }
}

resource "aws_cloudwatch_log_metric_filter" "db_unavailable" {
  name           = "${local.name}-api-db-unavailable"
  log_group_name = aws_cloudwatch_log_group.api.name
  pattern        = "{ $.event = \"db_unavailable\" }"

  metric_transformation {
    name      = "DbUnavailable"
    namespace = "ShipSafe"
    value     = "1"
    unit      = "Count"
  }
}

# --- Alarms: 10, all named shipsafe-*, ALARM goes to the alert topic -----------------
# No ok_actions: they also fire when a new alarm first gets data (INSUFFICIENT_DATA -> OK),
# which sent 10 meaningless emails at every apply in M6C. Recovery (ALARM -> OK) emails
# come from an EventBridge rule in infra/bootstrap instead.

resource "aws_cloudwatch_metric_alarm" "alb_target_5xx" {
  alarm_name          = "${local.name}-alb-target-5xx"
  alarm_description   = "API returned 5xx responses (more than 5 in a minute)."
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HTTPCode_Target_5XX_Count"
  dimensions          = local.alb_dimensions
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 5
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "alb_p95_latency" {
  alarm_name          = "${local.name}-alb-p95-latency"
  alarm_description   = "API p95 response time above 1 s for 3 consecutive minutes."
  namespace           = "AWS/ApplicationELB"
  metric_name         = "TargetResponseTime"
  dimensions          = local.alb_dimensions
  extended_statistic  = "p95"
  period              = 60
  evaluation_periods  = 3
  threshold           = 1
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "healthy_targets" {
  alarm_name          = "${local.name}-api-healthy-targets"
  alarm_description   = "Fewer than ${var.desired_count} healthy API targets, across both target groups, for 3 consecutive minutes."
  evaluation_periods  = 3
  threshold           = var.desired_count
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions

  # Canary deploys (ADR-0008) move the API between two target groups, so the group that
  # serves traffic changes with every deploy. Count healthy targets across both.
  metric_query {
    id          = "healthy"
    label       = "Healthy API targets (both target groups)"
    expression  = "FILL(tg_api, 0) + FILL(tg_api_alt, 0)"
    return_data = true
  }

  metric_query {
    id = "tg_api"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HealthyHostCount"
      dimensions  = local.target_group_dimensions
      stat        = "Minimum"
      period      = 60
    }
  }

  metric_query {
    id = "tg_api_alt"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HealthyHostCount"
      dimensions = {
        LoadBalancer = aws_lb.main.arn_suffix
        TargetGroup  = aws_lb_target_group.api_alt.arn_suffix
      }
      stat   = "Minimum"
      period = 60
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "dlq_not_empty" {
  alarm_name          = "${local.name}-jobs-dlq-not-empty"
  alarm_description   = "A job message reached the dead-letter queue (failed maxReceiveCount times)."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.jobs_dlq.name }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "jobs_oldest_message_age" {
  alarm_name          = "${local.name}-jobs-oldest-message-age"
  alarm_description   = "A job has waited more than 5 minutes: the worker is down or falling behind."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateAgeOfOldestMessage"
  dimensions          = { QueueName = aws_sqs_queue.jobs.name }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  threshold           = 300
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "db_pool_failed" {
  alarm_name          = "${local.name}-db-pool-failed"
  alarm_description   = "A task's database pool gave up and the process exited (ECS replaces it)."
  namespace           = "ShipSafe"
  metric_name         = "DbPoolFailed"
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions

  depends_on = [aws_cloudwatch_log_metric_filter.db_pool_failed]
}

resource "aws_cloudwatch_metric_alarm" "db_unavailable" {
  alarm_name          = "${local.name}-db-unavailable"
  alarm_description   = "The API answered 503 because the database was unavailable."
  namespace           = "ShipSafe"
  metric_name         = "DbUnavailable"
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions

  depends_on = [aws_cloudwatch_log_metric_filter.db_unavailable]
}

resource "aws_cloudwatch_metric_alarm" "rds_cpu" {
  alarm_name          = "${local.name}-rds-cpu"
  alarm_description   = "RDS CPU above 80% for 3 consecutive minutes."
  namespace           = "AWS/RDS"
  metric_name         = "CPUUtilization"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main.identifier }
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 3
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "rds_free_storage" {
  alarm_name          = "${local.name}-rds-free-storage"
  alarm_description   = "RDS free storage below 2 GiB (of 20)."
  namespace           = "AWS/RDS"
  metric_name         = "FreeStorageSpace"
  dimensions          = { DBInstanceIdentifier = aws_db_instance.main.identifier }
  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 2 * 1024 * 1024 * 1024
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

# Metric math: the share of requests that ended in a 5xx, over 5 minutes, ignored below
# 20 requests (a handful of errors on almost no traffic is noise, not a burnt budget).
resource "aws_cloudwatch_metric_alarm" "slo_fast_burn" {
  alarm_name          = "${local.name}-slo-fast-burn"
  alarm_description   = "Availability SLO (99.5%) error budget burning 14.4x too fast: ${local.slo_fast_burn_threshold_pct}% or more of requests failed in 5 minutes."
  evaluation_periods  = 1
  threshold           = local.slo_fast_burn_threshold_pct
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions

  metric_query {
    id          = "error_pct"
    label       = "5xx share of requests (%)"
    expression  = "IF(requests >= 20, 100 * (FILL(target_5xx, 0) + FILL(elb_5xx, 0)) / requests, 0)"
    return_data = true
  }

  metric_query {
    id = "requests"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "RequestCount"
      dimensions  = local.alb_dimensions
      stat        = "Sum"
      period      = 300
    }
  }

  metric_query {
    id = "target_5xx"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_Target_5XX_Count"
      dimensions  = local.alb_dimensions
      stat        = "Sum"
      period      = 300
    }
  }

  metric_query {
    id = "elb_5xx"
    metric {
      namespace   = "AWS/ApplicationELB"
      metric_name = "HTTPCode_ELB_5XX_Count"
      dimensions  = local.alb_dimensions
      stat        = "Sum"
      period      = 300
    }
  }
}

# --- Dashboard ---------------------------------------------------------------------

locals {
  all_alarm_arns = [
    aws_cloudwatch_metric_alarm.alb_target_5xx.arn,
    aws_cloudwatch_metric_alarm.alb_p95_latency.arn,
    aws_cloudwatch_metric_alarm.healthy_targets.arn,
    aws_cloudwatch_metric_alarm.dlq_not_empty.arn,
    aws_cloudwatch_metric_alarm.jobs_oldest_message_age.arn,
    aws_cloudwatch_metric_alarm.db_pool_failed.arn,
    aws_cloudwatch_metric_alarm.db_unavailable.arn,
    aws_cloudwatch_metric_alarm.rds_cpu.arn,
    aws_cloudwatch_metric_alarm.rds_free_storage.arn,
    aws_cloudwatch_metric_alarm.slo_fast_burn.arn,
  ]
  lb  = aws_lb.main.arn_suffix
  tg  = aws_lb_target_group.api.arn_suffix
  db  = aws_db_instance.main.identifier
  ecs = aws_ecs_cluster.main.name
}

resource "aws_cloudwatch_dashboard" "main" {
  dashboard_name = local.name
  dashboard_body = jsonencode({
    widgets = [
      {
        type       = "alarm", x = 0, y = 0, width = 24, height = 3
        properties = { title = "Alarms", alarms = local.all_alarm_arns }
      },
      {
        type = "metric", x = 0, y = 3, width = 8, height = 6
        properties = {
          title = "Requests and 5xx (per minute)", region = var.region, view = "timeSeries", stat = "Sum", period = 60
          metrics = [
            ["AWS/ApplicationELB", "RequestCount", "LoadBalancer", local.lb],
            [".", "HTTPCode_Target_5XX_Count", ".", "."],
            [".", "HTTPCode_ELB_5XX_Count", ".", "."],
          ]
        }
      },
      {
        type = "metric", x = 8, y = 3, width = 8, height = 6
        properties = {
          title = "Response time (s)", region = var.region, view = "timeSeries", period = 60
          metrics = [
            ["AWS/ApplicationELB", "TargetResponseTime", "LoadBalancer", local.lb, { stat = "p50" }],
            ["...", { stat = "p95" }],
          ]
        }
      },
      {
        type = "metric", x = 16, y = 3, width = 8, height = 6
        properties = {
          title = "Healthy API targets (shipsafe-api, shipsafe-api-alt)", region = var.region, view = "timeSeries", stat = "Minimum", period = 60
          metrics = [
            ["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", local.tg, "LoadBalancer", local.lb],
            [".", ".", ".", aws_lb_target_group.api_alt.arn_suffix, ".", "."],
          ]
        }
      },
      {
        type = "metric", x = 0, y = 9, width = 8, height = 6
        properties = {
          title = "Jobs queue and DLQ", region = var.region, view = "timeSeries", stat = "Maximum", period = 60
          metrics = [
            ["AWS/SQS", "ApproximateNumberOfMessagesVisible", "QueueName", aws_sqs_queue.jobs.name],
            ["...", aws_sqs_queue.jobs_dlq.name],
            [".", "ApproximateAgeOfOldestMessage", ".", aws_sqs_queue.jobs.name, { yAxis = "right" }],
          ]
        }
      },
      {
        type = "metric", x = 8, y = 9, width = 8, height = 6
        properties = {
          title = "ECS CPU and memory (%)", region = var.region, view = "timeSeries", stat = "Average", period = 60
          metrics = [
            ["AWS/ECS", "CPUUtilization", "ClusterName", local.ecs, "ServiceName", aws_ecs_service.api.name],
            [".", "MemoryUtilization", ".", ".", ".", "."],
            [".", "CPUUtilization", ".", ".", ".", aws_ecs_service.worker.name],
            [".", "MemoryUtilization", ".", ".", ".", "."],
          ]
        }
      },
      {
        type = "metric", x = 16, y = 9, width = 8, height = 6
        properties = {
          title = "Database and app events", region = var.region, view = "timeSeries", period = 60
          metrics = [
            ["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", local.db, { stat = "Average" }],
            [".", "DatabaseConnections", ".", ".", { stat = "Maximum", yAxis = "right" }],
            ["ShipSafe", "DbUnavailable", { stat = "Sum", yAxis = "right" }],
            [".", "DbPoolFailed", { stat = "Sum", yAxis = "right" }],
          ]
        }
      },
    ]
  })
}
