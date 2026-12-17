variable "environment" {
  description = "Environment name; must match the GitHub environment (dev, test, prod)"
  type        = string
}

variable "region" {
  type    = string
  default = "ca-central-1"
}

variable "github_repo" {
  description = "GitHub repository allowed to assume the role (owner/name)"
  type        = string
  default     = "bcgov/ehpr2"
}

variable "state_bucket" {
  description = "Terraform remote state bucket the role may read and write"
  type        = string
}

variable "permissions_boundary_arn" {
  type    = string
  default = null
}
