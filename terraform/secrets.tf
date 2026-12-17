# Secrets live in AWS Secrets Manager and plain configuration in SSM Parameter Store.
# Both should be manually populated for each environment (names below).

# --- Secrets Manager (plain-string secrets) ---
data "aws_secretsmanager_secret_version" "postgres_password" {
  secret_id = "/${var.project_code}/${var.target_env}/postgres/password"
}

data "aws_secretsmanager_secret_version" "slack_alerts_webhook_url" {
  secret_id = "/${var.project_code}/${var.target_env}/slack/alerts_webhook_url"
}

data "aws_secretsmanager_secret_version" "jwt_secret" {
  secret_id = "/${var.project_code}/${var.target_env}/jwt_secret"
}

# --- SSM Parameter Store (configuration, not secret) ---

data "aws_ssm_parameter" "enable_update_confirmation" {
  name = "/${var.project_code}/${var.target_env}/mail/enable_update_confirmation"
}

data "aws_ssm_parameter" "keycloak_auth_url" {
  name = "/${var.project_code}/${var.target_env}/keycloak_auth_url"
}

data "aws_ssm_parameter" "keycloak_realm" {
  name = "/${var.project_code}/${var.target_env}/keycloak_realm"
}

data "aws_ssm_parameter" "keycloak_client_id" {
  name = "/${var.project_code}/${var.target_env}/keycloak_client_id"
}
