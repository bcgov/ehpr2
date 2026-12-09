// Not working at the moment
// module "network" {
//   source      = "git::https://github.com/BCDevOps/terraform-octk-aws-sea-network-info.git//?ref=master"
//   environment = var.target_env
// }

// LZA account naming: VPC is tagged "Dev"; subnets are "Dev-App-A", "Dev-Data-B", etc.
// The web tier (subnets and security group) is not used by any resource, so it is not looked up.
locals {
	env_map = {
		dev = "Dev"
		test = "Test"
		prod = "Prod"
		sandbox = "Sandbox"
		unclass = "UnClass"
	}
	environment = local.env_map[lower(var.target_env)]
	vpc_name = local.environment
	availability_zones = ["A", "B"]
	app_subnet_names = [for az in local.availability_zones : "${local.environment}-App-${az}"]
	data_subnet_names = [for az in local.availability_zones : "${local.environment}-Data-${az}"]

	app_security_group_name = "App"
	data_security_group_name = "Data"
}

data "aws_vpc" "main" {
	filter {
		name = "tag:Name"
		values = [local.vpc_name]
	}
}

data "aws_subnets" "app" {
	filter {
		name = "vpc-id"
		values = [data.aws_vpc.main.id]
	}
	filter {
		name = "tag:Name"
		values = local.app_subnet_names
	}
}

data "aws_subnets" "data" {
	filter {
		name = "vpc-id"
		values = [data.aws_vpc.main.id]
	}
	filter {
		name = "tag:Name"
		values = local.data_subnet_names
	}
}

data "aws_security_group" "app" {
	vpc_id = data.aws_vpc.main.id
	name = local.app_security_group_name
}

data "aws_security_group" "data" {
	vpc_id = data.aws_vpc.main.id
	name = local.data_security_group_name
}
