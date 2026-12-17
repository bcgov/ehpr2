# EHPR
# Default Environments
-include ./.env

export $(shell sed 's/=.*//' ./.env)

# Project
export PROJECT := $(or $(PROJECT),ehpr)


# Runtime and application Environments specific variable
export ENV_NAME ?= dev
export POSTGRES_USERNAME ?= freshworks

# Integration testing variables
export TEST_POSTGRES_HOST := localhost
export TEST_POSTGRES_USERNAME := freshworks
export TEST_POSTGRES_PASSWORD := password
export TEST_POSTGRES_DATABASE := ehpr_test
export TEST_POSTGRES_PORT := 5433

# Git
export COMMIT_SHA:=$(shell git rev-parse --short=7 HEAD)
export LAST_COMMIT_MESSAGE:=$(shell git log -1 --oneline --decorate=full --no-color --format="%h, %cn, %f, %D" | sed 's/->/:/')

# Docker container names
LOCAL_API_CONTAINER_NAME = $(PROJECT)_api

# AWS Environments variables
export AWS_REGION ?= ca-central-1
NAMESPACE = $(PROJECT)-$(ENV_NAME)
APP_SRC_BUCKET = $(NAMESPACE)-app-dist-$(LZA_PROJECT)
API_SRC_BUCKET = $(NAMESPACE)-api-$(LZA_PROJECT)

# Terraform variables
TERRAFORM_DIR = terraform
export BOOTSTRAP_ENV=terraform/bootstrap


# FE Env Vars
export NEXT_PUBLIC_API_URL ?= /api/v1
export NEXT_PUBLIC_KC_URL ?= http://localhost:8080
export NEXT_PUBLIC_KC_REALM ?= ehpr
export NEXT_PUBLIC_KC_CLIENT_ID ?= ehpr-app
export NEXT_PUBLIC_KC_REDIRECT_URI ?= http://localhost:3000/login
export NEXT_PUBLIC_FEATURE_MASS_EMAIL ?= true

ifeq ($(ENV_NAME), prod)
DOMAIN=ehpr.gov.bc.ca
BASTION_INSTANCE_ID = $(BASTION_INSTANCE_ID_PROD)
DB_HOST = $(DB_HOST_PROD)
endif

ifeq ($(ENV_NAME), dev) 
DOMAIN=dev.ehpr.gov.bc.ca
BASTION_INSTANCE_ID = $(BASTION_INSTANCE_ID_DEV)
DB_HOST = $(DB_HOST_DEV)
endif

ifeq ($(ENV_NAME), test) 
DOMAIN=test.ehpr.gov.bc.ca
BASTION_INSTANCE_ID = $(BASTION_INSTANCE_ID_TEST)
DB_HOST = $(DB_HOST_TEST)
endif

export MAIL_FROM = EHPRDoNotReply@$(DOMAIN)

define TFVARS_DATA
target_env = "$(ENV_NAME)"
project_code = "$(PROJECT)"
api_artifact = "build/api.zip"
app_sources = "build/app"
app_sources_bucket = "$(APP_SRC_BUCKET)"
api_sources_bucket = "$(API_SRC_BUCKET)"
domain = "$(DOMAIN)"
db_username = "$(POSTGRES_USERNAME)"
mail_from = "$(MAIL_FROM)"
build_id = "$(COMMIT_SHA)"
build_info = "$(LAST_COMMIT_MESSAGE)"
target_aws_account_id = "$(AWS_ACCOUNT_ID)"
feature_mass_email = "$(NEXT_PUBLIC_FEATURE_MASS_EMAIL)"
endef
export TFVARS_DATA

# Terraform cloud backend config variables
# LZA 
LZA_PROJECT = a6ec23

# Terraform Cloud backend config variables
define TF_BACKEND_CFG
bucket = "terraform-remote-state-$(LZA_PROJECT)-$(ENV_NAME)"
key = ".terraform/terraform.tfstate"
region = "ca-central-1"
use_lockfile = true
endef
export TF_BACKEND_CFG


.PHONY: app-local print-env start-local-db bootstrap bootstrap-terraform setup-cert

# Aliases 
bootstrap-terraform: print-env bootstrap
build-terraform-artifact: clean-yarn print-env pre-build build-api

# Local Development
build-artifact-local: build-terraform-artifact
	@yarn
clean-yarn: 
	@rm -rf node_modules
	@yarn
print-env:
	@echo "\n**** ENVIRONMENTS ****\n"
	@echo "\nProject: $(PROJECT)"
	@echo "\nNODE_ENV: $(NODE_ENV)"
	@echo "\nNAMESPACE=$(NAMESPACE)"
	@echo
	@echo ./$(TERRAFORM_DIR)/.auto.tfvars:
	@echo "$$TFVARS_DATA"
	@echo
	@echo ./$(TERRAFORM_DIR)/backend.hcl:
	@echo "$$TF_BACKEND_CFG"
	@echo "\n*********************\n"

watch-app-local: print-env start-local-db
	@echo "++\n***** Running api + web in local Node server\n++"
	@yarn 
	@yarn watch

app-local: print-env start-local-db
	@echo "++\n***** Running api + web in local Node server\n++"
	@yarn 
	@yarn start:local

debug: print-env start-local-db
	@echo "++\n***** Debugging api + web in local Node server\n++"
	@yarn
	@yarn debug

start-local-db:
	@echo "++\n***** Starting local database\n++"
	@docker compose up -d db 
	@echo "++\n*****"

stop-local-db:
	@echo "++\n***** Stopping local database\n++"
	@docker compose stop db
	@echo "++\n*****"

docker-down:
	@echo "++\n***** Stopping Docker containers\n++"
	@docker compose down
	@echo "++\n*****"

docker-build:
	@echo "++\n***** Running docker compose\n++"
	@docker compose build
	@echo "++\n*****"

setup-cert:
	@echo "++\n***** Setting up Zscaler certificate\n++"
	@chmod +x ./certs/macos-setup.sh && ./certs/macos-setup.sh
	@echo "++\n*****"

docker-run:
	@echo "++\n***** Running docker compose\n++"
	@yarn
	@docker compose build
	@docker compose up
	@echo "++\n*****"

api-unit-test:
	@echo "++\n***** Running API unit tests\n++"
	@yarn workspace @ehpr/api build
	@yarn workspace @ehpr/api test
	@echo "++\n*****"

start-test-db:
	NODE_ENV=test docker compose -f docker-compose.test.yaml up --build -d

stop-test-db:
	NODE_ENV=test docker compose -f docker-compose.test.yaml down

start-keycloak:
	docker compose up -d keycloak

stop-keycloak:
	docker compose down keycloak

api-integration-test: 
	@make start-test-db 
	@echo "++\n***** Running API integration tests\n++"
	@yarn workspace @ehpr/api build
	@yarn workspace @ehpr/api test:e2e
	@echo "++\n*****"
	@make stop-test-db

accessibility-test:
	@echo "++\n***** Running front end accessibility tests\n++"
	@yarn workspace @ehpr/accessibility accessibility-test
	@echo "++\n*****"

generate-accessibility-results:
	@echo "++\n***** Generating Github Comment from Test Results\n++"
	@yarn workspace @ehpr/accessibility generate-accessibility-results
	@echo "++\n*****"

# Build application stack

pre-build:
	@echo "++\n***** Pre-build Terraform artifact\n++"
	@rm -rf ./terraform/build || true
	@mkdir -p ./terraform/build
	@echo "++\n*****"

build-api:
	@echo "++\n***** Building API for AWS\n++"
	@echo 'Building api package... \n' 
	@yarn workspace @ehpr/api build
	@echo 'Updating prod dependencies...\n'
	@yarn workspaces focus @ehpr/api --production
	@echo 'Deleting existing build dir...\n'
	@rm -rf ./.build || true
	@echo 'Creating build dir...\n'
	@mkdir -p .build/api
	@echo 'Copy Node modules....\n' && cp -r node_modules .build/api
	@echo 'Unlink local packages...\n' && rm -rf .build/api/node_modules/@ehpr/*
	@echo 'Hardlink local packages...\n' 
	@cp -r ./packages/* .build/api/node_modules/@ehpr/
	@echo 'Copy api ...\n' && cp -r apps/api/dist/* .build/api
	@echo 'Creating Zip ...\n' && cd .build && zip -r api.zip ./api && cd ..
	@echo 'Copying to terraform build location...\n'
	@cp ./.build/api.zip ./terraform/build/api.zip
	@echo 'Done!\n'
	@echo "++\n****"

build-web:
	@echo "++\n***** Building Web for AWS\n++"
	@yarn workspace @ehpr/web build
	@mv ./apps/web/out ./terraform/build/app
	@echo "++\n*****"

export-submission:
	@yarn workspace @ehpr/api export-submission

# AWS / Terraform commands

bootstrap:
	## Set-up a S3 bucket for storing terraform state.
	## Only needs to be run once per environment, globally.
	terraform -chdir=$(BOOTSTRAP_ENV) init -input=false -reconfigure \
		-backend-config='path=$(ENV_NAME).tfstate'
	terraform -chdir=$(BOOTSTRAP_ENV) apply -auto-approve -input=false \
		-var='namespace=$(NAMESPACE)'

write-config-tf:
	@echo "$$TFVARS_DATA" > $(TERRAFORM_DIR)/.auto.tfvars
	@echo "$$TF_BACKEND_CFG" > $(TERRAFORM_DIR)/backend.hcl


init-tf: write-config-tf
	# Initializing the terraform environment
	@terraform -chdir=$(TERRAFORM_DIR) init -input=false \
		-reconfigure \
		-backend-config=backend.hcl -upgrade

plan: init-tf
	# Creating all AWS infrastructure.
	@terraform -chdir=$(TERRAFORM_DIR) plan

deploy-infra: init-tf 
	# Creating all AWS infrastructure.
	@terraform -chdir=$(TERRAFORM_DIR) apply -auto-approve -input=false

destroy: init-tf
	terraform -chdir=$(TERRAFORM_DIR) destroy

deploy-app:
	test -n $(CLOUDFRONT_ID)
	aws s3 sync ./terraform/build/app s3://$(APP_SRC_BUCKET) --delete

deploy-app-manual: deploy-app
	aws --region $(AWS_REGION) cloudfront create-invalidation --distribution-id $(CLOUDFRONT_ID) --paths "/*"

# Upload zipped 
deploy-api:
	aws s3 cp ./terraform/build/api.zip s3://$(API_SRC_BUCKET)/api-lambda-s3 --region $(AWS_REGION)
	aws lambda update-function-code --function-name ehpr-$(ENV_NAME)-api --s3-bucket $(API_SRC_BUCKET) --s3-key "api-lambda-s3" --region $(AWS_REGION) > /dev/null

# Deployment CMD
tag-dev:
ifdef comment
	@git tag -fa dev -m "Deploy dev: $(comment)"
else
	@git tag -fa dev -m "Deploy dev: $(git rev-parse --abbrev-ref HEAD)"
endif
	@git push --force origin refs/tags/dev:refs/tags/dev

tag-test:
ifdef comment
	@git tag -fa test -m "Deploy test: $(comment)"
else
	@git tag -fa test -m "Deploy test: $(git rev-parse --abbrev-ref HEAD)"
endif
	@git push --force origin refs/tags/test:refs/tags/test

tag-prod:
ifndef version
	@echo "++\n***** ERROR: version not set.\n++"
	@exit 1
else
	@git tag -fa $(version) -m "EHPR release version: $(version)"
	@git push --force origin refs/tags/$(version):refs/tags/$(version)
	@git tag -fa prod -m "Deploy prod: $(version)"
	@git push --force origin refs/tags/prod:refs/tags/prod
endif

tag-security:
	@git tag -fa security -m "EHPR security test"
	@git push --force origin refs/tags/security:refs/tags/security

# Typeorm Migrations

migration-generate:
	@docker exec $(LOCAL_API_CONTAINER_NAME) yarn workspace @ehpr/api typeorm migration:generate -n $(name)

migration-revert:
	@docker exec $(LOCAL_API_CONTAINER_NAME) yarn workspace @ehpr/api typeorm migration:revert

# docker exec ehpr_api yarn typeorm migration:generate -n AddSubmissionEntity

# DB tunnel through the Terraform-managed bastion (dev). No SSH keys: SSM port forwarding.
# Usage: make db-tunnel DB_ENDPOINT=<aurora cluster endpoint> [LOCAL_PORT=5454]  -> localhost:$(LOCAL_PORT)
LOCAL_PORT ?= 5454
db-tunnel:
	@test -n "$(DB_ENDPOINT)" || (echo "DB_ENDPOINT is required"; exit 1)
	aws ssm start-session --region $(AWS_REGION) \
		--target $$(terraform -chdir=$(TERRAFORM_DIR) output -raw bastion_instance_id) \
		--document-name AWS-StartPortForwardingSessionToRemoteHost \
		--parameters '{"host":["$(DB_ENDPOINT)"],"portNumber":["5432"],"localPortNumber":["$(LOCAL_PORT)"]}'

# DB Tunneling (legacy, SSH over SSM)
open-db-tunnel:
	# Needs exported credentials for a matching LZA space
	@echo "Running for ENV_NAME=$(ENV_NAME)\n"
	@echo "Host Instance Id: $(BASTION_INSTANCE_ID) | $(BASTION_INSTANCE_ID_DEV) | $(DOMAIN)\n"
	@echo "DB HOST URL: $(DB_HOST)\n"
	# Checking you have the SSM plugin for the AWS cli installed
	session-manager-plugin
	rm ssh-keypair ssh-keypair.pub || true
	ssh-keygen -t rsa -f ssh-keypair -N ''
	aws ec2-instance-connect send-ssh-public-key --instance-id $(BASTION_INSTANCE_ID) --availability-zone ca-central-1b --instance-os-user ssm-user --ssh-public-key file://ssh-keypair.pub
	ssh -i ssh-keypair ssm-user@$(BASTION_INSTANCE_ID) -L $(LOCAL_PORT):$(DB_HOST):5432 -o ProxyCommand="aws ssm start-session --target %h --document-name AWS-StartSSHSession --parameters 'portNumber=%p'"
