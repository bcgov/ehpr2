resource "aws_ses_domain_identity" "ses_domain" {
  count  = local.has_domain ? 1 : 0
  domain = var.domain
}

resource "aws_ses_domain_mail_from" "mail_from" {
  count            = local.has_domain ? 1 : 0
  domain           = aws_ses_domain_identity.ses_domain[0].domain
  mail_from_domain = "mail.${var.domain}"
}

resource "aws_ses_domain_dkim" "dkim" {
  count  = local.has_domain ? 1 : 0
  domain = aws_ses_domain_identity.ses_domain[0].domain
}

