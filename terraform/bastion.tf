# Bastion host for database access (dev only).
#
# No inbound rules and no SSH keys: access is through AWS Systems Manager
# Session Manager port forwarding (see docs/LZA-MIGRATION.md, "Connect to the
# database"). It sits in an App subnet and carries the LZA "App" security group,
# which already has access to the Data security group on 5432 (same path the
# API Lambda uses), so the LZA-managed Data security group is not modified.
# Requires the VPC to reach the SSM endpoints (LZA provides them).

locals {
  has_bastion = var.target_env == "dev"
}

data "aws_ssm_parameter" "bastion_ami" {
  count = local.has_bastion ? 1 : 0
  name  = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

data "aws_iam_policy_document" "bastion_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "bastion" {
  count                = local.has_bastion ? 1 : 0
  name                 = "${local.namespace}-bastion"
  assume_role_policy   = data.aws_iam_policy_document.bastion_assume.json
  permissions_boundary = var.permissions_boundary_arn
}

resource "aws_iam_role_policy_attachment" "bastion_ssm" {
  count      = local.has_bastion ? 1 : 0
  role       = aws_iam_role.bastion[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# LZA configures Session Manager to log every session to an encrypted CloudWatch
# log group and S3 bucket. An instance role without these policies cannot open
# a session. They are the same policies the platform's default SSM role carries
# (EC2-Default-SSM-AD-Role), which the previous environment's bastion used.
# Looked up by ARN: the deploy role can call iam:GetPolicy but not iam:ListPolicies.
data "aws_iam_policy" "lza_session_logging" {
  count = local.has_bastion ? 1 : 0
  arn   = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/AWSAccelerator-SessionManagerLogging"
}

data "aws_iam_policy" "lza_ssm_s3" {
  count = local.has_bastion ? 1 : 0
  arn   = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/AWSAccelerator-Default-SSM-S3-Policy"
}

resource "aws_iam_role_policy_attachment" "bastion_lza_session_logging" {
  count      = local.has_bastion ? 1 : 0
  role       = aws_iam_role.bastion[0].name
  policy_arn = data.aws_iam_policy.lza_session_logging[0].arn
}

resource "aws_iam_role_policy_attachment" "bastion_lza_ssm_s3" {
  count      = local.has_bastion ? 1 : 0
  role       = aws_iam_role.bastion[0].name
  policy_arn = data.aws_iam_policy.lza_ssm_s3[0].arn
}

resource "aws_iam_instance_profile" "bastion" {
  count = local.has_bastion ? 1 : 0
  name  = "${local.namespace}-bastion"
  role  = aws_iam_role.bastion[0].name
}

# Outbound only: HTTPS to the SSM endpoints. Database reachability comes from
# the LZA "App" security group attached below.
resource "aws_security_group" "bastion" {
  count       = local.has_bastion ? 1 : 0
  name        = "${local.namespace}-bastion"
  description = "Bastion: no inbound, HTTPS outbound for SSM"
  vpc_id      = data.aws_vpc.main.id
}

resource "aws_vpc_security_group_egress_rule" "bastion_https" {
  count             = local.has_bastion ? 1 : 0
  security_group_id = aws_security_group.bastion[0].id
  description       = "HTTPS to SSM endpoints"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_instance" "bastion" {
  count                  = local.has_bastion ? 1 : 0
  ami                    = data.aws_ssm_parameter.bastion_ami[0].value
  instance_type          = "t3.nano"
  subnet_id              = sort(data.aws_subnets.app.ids)[0]
  iam_instance_profile   = aws_iam_instance_profile.bastion[0].name
  vpc_security_group_ids = [aws_security_group.bastion[0].id, data.aws_security_group.app.id]

  metadata_options {
    http_tokens   = "required" # IMDSv2 only
    http_endpoint = "enabled"
  }

  root_block_device {
    encrypted   = true
    volume_type = "gp3"
    volume_size = 8
  }

  tags = {
    Name = "${local.namespace}-bastion"
  }

  lifecycle {
    # Newer AL2023 AMIs are published regularly; replace deliberately
    ignore_changes = [ami]
  }
}

output "bastion_instance_id" {
  description = "Instance id for SSM port forwarding (null outside dev)"
  value       = local.has_bastion ? aws_instance.bastion[0].id : null
}
