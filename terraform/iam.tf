data "aws_iam_policy_document" "lambda_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "lambda" {
  name                 = "${local.namespace}-lambda"
  description          = "Lambda execution role for ${local.namespace}"
  assume_role_policy   = data.aws_iam_policy_document.lambda_assume.json
  permissions_boundary = var.permissions_boundary_arn
}

# CloudWatch Logs + VPC network interfaces
resource "aws_iam_role_policy_attachment" "lambda_vpc" {
  role       = aws_iam_role.lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

# Replaces the CloudWatch/SQS/S3/SES FullAccess managed policies (the API uses SES only)
data "aws_iam_policy_document" "lambda_app" {
  statement {
    sid     = "SendEmail"
    actions = ["ses:SendEmail", "ses:SendRawEmail", "ses:SendBulkEmail"]
    resources = local.has_domain ? [
      aws_ses_domain_identity.ses_domain[0].arn,
      "arn:aws:ses:${var.region}:${data.aws_caller_identity.current.account_id}:configuration-set/*",
    ] : ["*"]
  }
}

resource "aws_iam_role_policy" "lambda_app" {
  name   = "app"
  role   = aws_iam_role.lambda.id
  policy = data.aws_iam_policy_document.lambda_app.json
}
