# GitHub Actions deploy role (OIDC) for one environment.
#
# Deliberately a separate Terraform root from ../ : the role that deploys the
# app must not be created or modified by the deploy itself. Apply this once per
# environment with an administrator role (see docs/LZA-MIGRATION.md).
#
# No account ID is hardcoded: it comes from the caller identity.

terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.10.0"
    }
  }

  backend "s3" {}
}

provider "aws" {
  region = var.region
}

data "aws_caller_identity" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  name       = "ehpr-${var.environment}-github-deploy"
  oidc_host  = "token.actions.githubusercontent.com"
}

data "aws_iam_policy_document" "trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = ["arn:aws:iam::${local.account_id}:oidc-provider/${local.oidc_host}"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringLike"
      variable = "${local.oidc_host}:sub"
      values   = ["repo:${var.github_repo}:environment:${var.environment}"]
    }
  }
}

data "aws_iam_policy_document" "deploy" {
  statement {
    sid       = "TerraformState"
    actions   = ["s3:ListBucket", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["arn:aws:s3:::${var.state_bucket}", "arn:aws:s3:::${var.state_bucket}/*"]
  }

  statement {
    sid       = "AppBuckets"
    actions   = ["s3:*"]
    resources = ["arn:aws:s3:::ehpr-${var.environment}-*", "arn:aws:s3:::ehpr-${var.environment}-*/*"]
  }

  statement {
    sid = "Services"
    actions = [
      "cloudfront:*", "lambda:*", "apigateway:*", "rds:*", "ses:*", "logs:*",
      "acm:ListCertificates", "acm:DescribeCertificate", "acm:GetCertificate", "acm:ListTagsForCertificate",
      "ssm:GetParameter", "ssm:GetParameters", "kms:Decrypt",
      "ec2:Describe*", "ec2:CreateNetworkInterface", "ec2:DeleteNetworkInterface",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "ReadSecrets"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = ["arn:aws:secretsmanager:${var.region}:${local.account_id}:secret:/*/${var.environment}/*"]
  }

  statement {
    sid       = "ReadLzaPolicies"
    actions   = ["iam:GetPolicy", "iam:GetPolicyVersion"]
    resources = ["arn:aws:iam::${local.account_id}:policy/AWSAccelerator-*"]
  }

  statement {
    sid = "ManagedRoles"
    actions = [
      "iam:GetRole", "iam:CreateRole", "iam:DeleteRole", "iam:UpdateRole", "iam:TagRole",
      "iam:PassRole", "iam:AttachRolePolicy", "iam:DetachRolePolicy",
      "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:GetRolePolicy",
      "iam:ListRolePolicies", "iam:ListAttachedRolePolicies",
      "iam:ListInstanceProfilesForRole", "iam:UpdateAssumeRolePolicy",
    ]
    resources = ["arn:aws:iam::${local.account_id}:role/ehpr-${var.environment}-*"]
  }

  statement {
    sid = "Bastion"
    actions = [
      "ec2:RunInstances", "ec2:TerminateInstances", "ec2:StopInstances", "ec2:StartInstances",
      "ec2:ModifyInstanceAttribute", "ec2:CreateTags", "ec2:DeleteTags",
      "ec2:CreateSecurityGroup", "ec2:DeleteSecurityGroup",
      "ec2:AuthorizeSecurityGroupEgress", "ec2:RevokeSecurityGroupEgress",
      "ec2:ModifySecurityGroupRules",
    ]
    resources = ["*"]
  }

  statement {
    sid = "InstanceProfiles"
    actions = [
      "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile", "iam:GetInstanceProfile",
      "iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile", "iam:TagInstanceProfile",
    ]
    resources = ["arn:aws:iam::${local.account_id}:instance-profile/ehpr-${var.environment}-*"]
  }

  statement {
    sid       = "ServiceLinkedRoles"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]
  }
}

resource "aws_iam_role" "deploy" {
  name                 = local.name
  description          = "GitHub Actions deploy role for EHPR ${var.environment}"
  assume_role_policy   = data.aws_iam_policy_document.trust.json
  permissions_boundary = var.permissions_boundary_arn
}

resource "aws_iam_role_policy" "deploy" {
  name   = "deploy"
  role   = aws_iam_role.deploy.id
  policy = data.aws_iam_policy_document.deploy.json
}

# Adopt the role that was first created by hand, instead of recreating it.
# Harmless once imported; remove for environments that never had a manual role.
import {
  to = aws_iam_role.deploy
  id = "ehpr-${var.environment}-github-deploy"
}

import {
  to = aws_iam_role_policy.deploy
  id = "ehpr-${var.environment}-github-deploy:deploy"
}

output "role_arn" {
  description = "Value for the AWS_SA_ROLE_ARN_LZA GitHub environment secret"
  value       = aws_iam_role.deploy.arn
}
