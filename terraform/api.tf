
resource "aws_s3_bucket" "api" {
  bucket = var.api_sources_bucket
}

resource "aws_s3_bucket_public_access_block" "api" {
  bucket                  = aws_s3_bucket.api.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "api" {
  bucket = aws_s3_bucket.api.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Placeholder package so the function can be created before CI uploads the real build.
# CI replaces the code with `aws lambda update-function-code`; Terraform ignores code changes.
data "archive_file" "empty_lambda" {
  type        = "zip"
  output_path = "${path.module}/.terraform/empty_lambda.zip"

  source {
    filename = "api/src/lambda.js"
    content  = "exports.handler = async () => ({ statusCode: 503, body: 'API not deployed yet' });\n"
  }
}

resource "aws_s3_object" "api_lambda" {
  bucket = aws_s3_bucket.api.bucket
  key    = "api-lambda-s3"
  source = data.archive_file.empty_lambda.output_path
  etag   = data.archive_file.empty_lambda.output_md5

  depends_on = [aws_s3_bucket_server_side_encryption_configuration.api]

  # CI overwrites this object with the real build
  lifecycle {
    ignore_changes = [source, etag, source_hash]
  }
}

resource "aws_lambda_function" "api" {
  description   = "API for ${local.namespace}"
  function_name = local.api_name
  role          = aws_iam_role.lambda.arn
  runtime       = "nodejs22.x"

  handler     = "api/src/lambda.handler"
  memory_size = var.function_memory_mb
  timeout     = 30

  source_code_hash = aws_s3_object.api_lambda.etag
  s3_bucket        = aws_s3_bucket.api.bucket
  s3_key           = aws_s3_object.api_lambda.key

  vpc_config {
    security_group_ids = [data.aws_security_group.app.id]
    subnet_ids         = data.aws_subnets.app.ids
  }

  lifecycle {
    ignore_changes = [
      # Ignore changes to tags, e.g. because a management agent
      # updates these based on some ruleset managed elsewhere.
      filename,
      source_code_hash,
      s3_key,
      s3_object_version,
    ]
  }
  environment {
    variables = {
      TARGET_ENV                 = var.target_env
      NODE_ENV                   = "production"
      AWS_S3_REGION              = var.region
      RUNTIME_ENV                = "hosted"
      DB_SSL                     = "verify"
      POSTGRES_HOST              = aws_rds_cluster.pgsql.endpoint
      POSTGRES_DATABASE          = aws_rds_cluster.pgsql.database_name
      POSTGRES_PASSWORD          = data.aws_secretsmanager_secret_version.postgres_password.secret_string
      POSTGRES_USERNAME          = var.db_username
      MAIL_FROM                  = var.mail_from
      DOMAIN                     = var.domain
      BUILD_ID                   = var.build_id
      BUILD_INFO                 = var.build_info
      SLACK_ALERTS_WEBHOOK_URL   = data.aws_secretsmanager_secret_version.slack_alerts_webhook_url.secret_string
      ENABLE_UPDATE_CONFIRMATION = data.aws_ssm_parameter.enable_update_confirmation.value
      KC_URL                     = data.aws_ssm_parameter.keycloak_auth_url.value
      KC_REALM                   = data.aws_ssm_parameter.keycloak_realm.value
      KC_CLIENT_ID               = data.aws_ssm_parameter.keycloak_client_id.value
      JWT_SECRET                 = data.aws_secretsmanager_secret_version.jwt_secret.secret_string
      FEATURE_MASS_EMAIL         = var.feature_mass_email
    }
  }
}

resource "aws_apigatewayv2_api" "api" {
  name          = local.api_name
  protocol_type = "HTTP"
}

resource "aws_apigatewayv2_integration" "api" {
  api_id             = aws_apigatewayv2_api.api.id
  integration_type   = "AWS_PROXY"
  connection_type    = "INTERNET"
  description        = local.api_name
  integration_method = "POST"
  integration_uri    = aws_lambda_function.api.invoke_arn
}

resource "aws_apigatewayv2_route" "api" {
  api_id    = aws_apigatewayv2_api.api.id
  route_key = "$default"
  target    = "integrations/${aws_apigatewayv2_integration.api.id}"
}

locals {
  api_gateway_log_format_with_newlines = <<EOF
{ 
"requestId":"$context.requestId",
"ip":"$context.identity.sourceIp",
"requestTime":"$context.requestTime",
"httpMethod":"$context.httpMethod",
"status":"$context.status",
"path":"$context.path",
"responseLength":"$context.responseLength",
"errorMessage":"$context.error.message"
}
EOF
  api_gateway_log_format               = replace(local.api_gateway_log_format_with_newlines, "\n", "")
}

resource "aws_cloudwatch_log_group" "api_gateway" {
  name = "api-gw/${local.api_name}/logs"

  lifecycle {
    ignore_changes = [
      retention_in_days,
      # LZA enforces KMS encryption on log groups after creation
      kms_key_id,
    ]
  }
}

resource "aws_apigatewayv2_stage" "api" {
  api_id      = aws_apigatewayv2_api.api.id
  name        = "$default"
  auto_deploy = true

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api_gateway.arn
    format          = local.api_gateway_log_format
  }
}

resource "aws_lambda_permission" "api_allow_gateway" {
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_stage.api.execution_arn}/*"
}
