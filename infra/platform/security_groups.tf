# Traffic path: internet -> ALB (443, 80 redirect) -> tasks (8080 only, only from the ALB).

resource "aws_security_group" "alb" {
  name        = "${local.name}-alb"
  description = "ShipSafe ALB: HTTPS and HTTP redirect from the internet, forwards to tasks only"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${local.name}-alb" }
}

resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  security_group_id = aws_security_group.alb.id
  description       = "HTTPS from the internet"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  #checkov:skip=CKV_AWS_260:Port 80 only answers with a 301 redirect to HTTPS (see the listener); no content is served over HTTP.
  security_group_id = aws_security_group.alb.id
  description       = "HTTP from the internet, redirected to HTTPS"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_egress_rule" "alb_to_tasks" {
  security_group_id            = aws_security_group.alb.id
  description                  = "Forward requests and health checks to tasks"
  referenced_security_group_id = aws_security_group.tasks.id
  ip_protocol                  = "tcp"
  from_port                    = var.container_port
  to_port                      = var.container_port
}

resource "aws_security_group" "tasks" {
  name        = "${local.name}-tasks"
  description = "ShipSafe API tasks: app port from the ALB only, HTTPS out for ECR and CloudWatch Logs"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${local.name}-tasks" }
}

resource "aws_vpc_security_group_ingress_rule" "tasks_from_alb" {
  security_group_id            = aws_security_group.tasks.id
  description                  = "App port from the ALB only"
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = var.container_port
  to_port                      = var.container_port
}

# Tasks only need HTTPS out: ECR API and CloudWatch Logs via the NAT gateway,
# image layers via the S3 gateway endpoint. DNS uses the VPC resolver, which
# security groups do not filter.
resource "aws_vpc_security_group_egress_rule" "tasks_https_out" {
  security_group_id = aws_security_group.tasks.id
  description       = "HTTPS to AWS APIs (ECR, CloudWatch Logs) and S3"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

# API tasks also reach PostgreSQL (in addition to HTTPS out).
resource "aws_vpc_security_group_egress_rule" "tasks_to_db" {
  security_group_id            = aws_security_group.tasks.id
  description                  = "PostgreSQL to the database only"
  referenced_security_group_id = aws_security_group.db.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

# --- Worker and migration task: no inbound at all ------------------------------

resource "aws_security_group" "worker" {
  name        = "${local.name}-worker"
  description = "ShipSafe worker: no inbound; HTTPS out (SQS, ECR, Logs) and PostgreSQL to the database"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${local.name}-worker" }
}

resource "aws_security_group" "migrate" {
  #checkov:skip=CKV2_AWS_5:Attached at run time: the migration task is started with aws ecs run-task, not by a Terraform-managed service.
  name        = "${local.name}-migrate"
  description = "ShipSafe migration task: no inbound; HTTPS out (ECR, Logs, Secrets Manager) and PostgreSQL to the database"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${local.name}-migrate" }
}

resource "aws_vpc_security_group_egress_rule" "job_runners_https_out" {
  for_each = {
    worker  = aws_security_group.worker.id
    migrate = aws_security_group.migrate.id
  }

  security_group_id = each.value
  description       = "HTTPS to AWS APIs"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_egress_rule" "job_runners_to_db" {
  for_each = {
    worker  = aws_security_group.worker.id
    migrate = aws_security_group.migrate.id
  }

  security_group_id            = each.value
  description                  = "PostgreSQL to the database only"
  referenced_security_group_id = aws_security_group.db.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

# --- Database: PostgreSQL in from the three client groups, nothing out ---------

resource "aws_security_group" "db" {
  name        = "${local.name}-db"
  description = "ShipSafe PostgreSQL: 5432 from the API, worker and migration task only"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${local.name}-db" }
}

resource "aws_vpc_security_group_ingress_rule" "db_from_clients" {
  for_each = {
    api     = aws_security_group.tasks.id
    worker  = aws_security_group.worker.id
    migrate = aws_security_group.migrate.id
  }

  security_group_id            = aws_security_group.db.id
  description                  = "PostgreSQL from ${each.key}"
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}
