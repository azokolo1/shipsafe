# M6 (ADR-0007): where alerts go, and cost anomaly detection. Persistent: the platform's
# alarms are created and destroyed with each session, but they need somewhere to send to.

# One topic for every ShipSafe alert: CloudWatch alarms (infra/platform looks it up by
# name) and Cost Anomaly Detection.
resource "aws_sns_topic" "alerts" {
  #checkov:skip=CKV_AWS_26:Not KMS-encrypted on purpose. CloudWatch alarms cannot publish to a topic encrypted with the AWS-managed key, so encryption would need a customer-managed key (about $1/month, already the largest line on this account's bill) to protect alarm names and states, which are not secret.
  name         = "shipsafe-alerts"
  display_name = "ShipSafe alerts"
}

data "aws_iam_policy_document" "alerts_topic" {
  statement {
    sid       = "OwnerManagesTopic"
    effect    = "Allow"
    actions   = ["sns:GetTopicAttributes", "sns:SetTopicAttributes", "sns:Subscribe", "sns:ListSubscriptionsByTopic", "sns:Publish", "sns:DeleteTopic", "sns:TagResource", "sns:UntagResource"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid       = "CloudWatchAlarmsFromThisAccount"
    effect    = "Allow"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  statement {
    sid       = "AlarmRecoveriesFromEventBridge"
    effect    = "Allow"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_cloudwatch_event_rule.alarm_recovered.arn]
    }
  }

  statement {
    sid       = "CostAnomalyAlerts"
    effect    = "Allow"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["costalerts.amazonaws.com"]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts_topic.json
}

# Stays "pending confirmation" until the link in AWS's email is clicked.
resource "aws_sns_topic_subscription" "alerts_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.budget_email
}

# AWS allows one "AWS services" monitor per account. If the account already has one
# (for example a console-created Default-Services-Monitor), import it rather than
# creating a second: see the M6A instructions in ADR-0007.
resource "aws_ce_anomaly_monitor" "services" {
  name              = "shipsafe-services-monitor"
  monitor_type      = "DIMENSIONAL"
  monitor_dimension = "SERVICE"
}

# Alert at once (IMMEDIATE requires SNS) when an anomaly's total impact reaches $2:
# small enough to matter on a ~$2/month account, large enough to ignore noise.
resource "aws_ce_anomaly_subscription" "alerts" {
  name             = "shipsafe-anomalies"
  frequency        = "IMMEDIATE"
  monitor_arn_list = [aws_ce_anomaly_monitor.services.arn]

  subscriber {
    type    = "SNS"
    address = aws_sns_topic.alerts.arn
  }

  threshold_expression {
    dimension {
      key           = "ANOMALY_TOTAL_IMPACT_ABSOLUTE"
      match_options = ["GREATER_THAN_OR_EQUAL"]
      values        = ["2"]
    }
  }

  depends_on = [aws_sns_topic_policy.alerts]
}

# Recovery emails only for real recoveries. CloudWatch alarm ok_actions also fire when a
# new alarm first gets data (INSUFFICIENT_DATA -> OK): in M6C that was 10 emails per apply.
# This rule matches ALARM -> OK only, for any shipsafe-* alarm, including future ones.
resource "aws_cloudwatch_event_rule" "alarm_recovered" {
  name        = "shipsafe-alarm-recovered"
  description = "A ShipSafe CloudWatch alarm went from ALARM back to OK."

  event_pattern = jsonencode({
    source        = ["aws.cloudwatch"]
    "detail-type" = ["CloudWatch Alarm State Change"]
    detail = {
      alarmName     = [{ prefix = "shipsafe-" }]
      state         = { value = ["OK"] }
      previousState = { value = ["ALARM"] }
    }
  })
}

resource "aws_cloudwatch_event_target" "alarm_recovered_email" {
  rule = aws_cloudwatch_event_rule.alarm_recovered.name
  arn  = aws_sns_topic.alerts.arn

  input_transformer {
    input_paths = {
      alarm = "$.detail.alarmName"
      time  = "$.time"
    }
    input_template = "\"RECOVERED: CloudWatch alarm <alarm> went from ALARM back to OK at <time> (UTC).\""
  }
}
