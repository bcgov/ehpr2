
# This is the IAM policy that the service account used in CI is going to carry. 

data "aws_iam_policy_document" "service_account" {
  statement {
    sid    = "AllowS3FullAccess"
    effect = "Allow"
    actions = [
      "s3:DeleteObject",
      "s3:GetBucketLocation",
      "s3:GetObject",
      "s3:ListBucket",
      "s3:PutObject",
      "s3:PutObjectAcl"
    ]
    resources = [
      aws_s3_bucket.app.arn,
      "${aws_s3_bucket.app.arn}/*",
      aws_s3_bucket.api.arn,
      "${aws_s3_bucket.api.arn}/*",
    ]
  }
  statement {
    sid    = "AllowCFInvalidationAccess"
    effect = "Allow"
    actions = [
      "cloudfront:CreateInvalidation",
      "cloudfront:GetInvalidation",
      "cloudfront:ListInvalidations",
    ]
    resources = [aws_cloudfront_distribution.app.arn]
  }
  statement {
    sid    = "AllowLambdaInvokeDeploy"
    effect = "Allow"
    actions = [
      "lambda:InvokeFunction",
      "lambda:UpdateFunctionCode",
    ]
    resources = [
      aws_lambda_function.api.arn,
    ]
  }
}

# Uncomment when output iam is required - Less noisy this way

# output "service_account_iam" {
#   value = data.aws_iam_policy_document.service_account.json
# }
