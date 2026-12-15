# One-off data restore Lambda (dev only, off by default).
# Enable with -var enable_restore=true, run it, then apply again without the flag to remove it.
# Build the package first: terraform/restore-lambda/build.sh
variable "enable_restore" {
  type    = bool
  default = false
}

resource "aws_lambda_function" "restore" {
  count         = var.enable_restore ? 1 : 0
  description   = "One-off data restore for ${local.namespace}"
  function_name = "${local.namespace}-restore"
  role          = aws_iam_role.lambda.arn
  runtime       = "nodejs22.x"
  handler       = "index.handler"
  memory_size   = 512
  timeout       = 300

  filename         = "${path.module}/restore-lambda/restore.zip"
  source_code_hash = var.enable_restore ? filebase64sha256("${path.module}/restore-lambda/restore.zip") : null

  vpc_config {
    security_group_ids = [data.aws_security_group.app.id]
    subnet_ids         = data.aws_subnets.app.ids
  }

  environment {
    variables = {
      POSTGRES_HOST     = aws_rds_cluster.pgsql.endpoint
      POSTGRES_DATABASE = aws_rds_cluster.pgsql.database_name
      POSTGRES_USERNAME = var.db_username
      POSTGRES_PASSWORD = data.aws_secretsmanager_secret_version.postgres_password.secret_string
      RESTORE_BUCKET    = aws_s3_bucket.api.bucket
    }
  }
}
