# EHPR migration to AWS Landing Zone Accelerator (LZA)

This document describes everything that changed on the `lza-migration` branch compared to `main`, and how to run the Terraform and deploy the app in the new account.

| | |
|---|---|
| Project code | `a6ec23` |
| Region | `ca-central-1` (CloudFront functions and the ACM certificate live in `us-east-1`) |
| Terraform | >= 1.10 (S3 native state locking), AWS provider `~> 6.10.0` |
| State bucket | `terraform-remote-state-a6ec23-<env>`, key `.terraform/terraform.tfstate` |

## 1. Architecture

- **Web**: Next.js static export in S3, served by CloudFront (origin access identity, as in the previous environment).
- **API**: NestJS on Lambda (`api/src/lambda.handler`, Node 22) behind an HTTP API Gateway, in the LZA App subnets.
- **Database**: Aurora PostgreSQL 15.17 (same as the previous environment) in the LZA Data subnets. TypeORM runs migrations at Lambda start.
- **Email**: SES (only when a custom domain is set). **Auth**: external Keycloak.

## 2. Changes compared to `main`

Each entry says what changed, what it does, and why it was needed in the LZA account.

### 2.1 Terraform (`terraform/`)

#### `main.tf`: toolchain
- **What:** `required_version = ">= 1.10"`, a new `hashicorp/archive ~> 2.4` provider, and `data "aws_caller_identity" "current"`. The `us-east-1` aliased AWS provider is kept.
- **Why:** The state backend now uses S3 native locking (`use_lockfile`), which needs Terraform 1.10 or later. The archive provider builds the placeholder Lambda package (see `api.tf`). The caller identity gives the account ID to IAM policies, so no ID is hardcoded in a public repo. The `us-east-1` provider is still required because CloudFront functions and its ACM certificate must live there.

#### `network.tf`: use the LZA network instead of creating one
- **What:** Looks up the existing LZA VPC (`Dev`), the app subnets (`Dev-App-A/B`), the data subnets (`Dev-Data-A/B`), and the security groups `App` and `Data`. Security groups are filtered by `vpc_id` because their names repeat across VPCs.
- **Why:** In LZA the network is owned by the platform team and delivered through the landing zone. Workloads must run inside it, not build their own VPC. The Lambda uses the App subnets and the App security group; Aurora uses the Data subnets and the Data security group.

#### `app.tf`: the web bucket
- **What:**
  - Removed the bucket ACL. Added `aws_s3_bucket_ownership_controls` set to `BucketOwnerEnforced`.
  - Added a public access block (all four settings on), default AES256 encryption, and versioning.
  - The bucket policy is now built from a policy document that allows `s3:GetObject` and `s3:ListBucket` only to the CloudFront origin access identity (the same mechanism as `main`), and denies any request not using TLS.
- **Why:** LZA creates buckets with ACLs disabled, so the old ACL resource fails. The public access block and encryption are LZA guardrails, and doing them explicitly keeps Terraform's state aligned with what LZA enforces. The TLS-deny rule is a common compliance control.

#### `cloudfront.tf`: WAF and optional domain
- **What:**
  - The origin access identity from `main` is kept (an origin access control was tried and reverted so this stays like for like with the previous environment).
  - Aliases and the ACM certificate lookup are conditional on `domain` being set (`count = local.has_domain ? 1 : 0`).
  - `lifecycle { ignore_changes = [web_acl_id] }`.
- **Why:** Making the domain optional lets the stack deploy while the ACM certificate is still pending DNS validation. LZA's Firewall Manager automatically attaches its managed WAF web ACL to every distribution, which Terraform would otherwise see as drift and try to remove on every plan.

#### `api.tf`: the API Lambda and gateway
- **What:**
  - API bucket gets a public access block and default encryption.
  - A placeholder zip is generated with `archive_file` (a minimal `api/src/lambda.js`) and uploaded as the initial Lambda package. The S3 object ignores changes to `source`, `etag` and `source_hash`, and the Lambda ignores `filename`, `source_code_hash`, `s3_key` and `s3_object_version`.
  - The API Gateway log group ignores `retention_in_days` and `kms_key_id`.
  - The Lambda gets `DB_SSL = "verify"` (see 2.4) and reads its secrets from Secrets Manager (see 2.3).
- **Why:** Terraform has to create a Lambda that needs a package, but real code is built and shipped by the pipeline (`make deploy-api`), so the placeholder lets a fresh account deploy infrastructure before any code exists. The ignore rules stop later `terraform apply` runs from reverting the real code back to the placeholder. LZA applies its own KMS key and retention to log groups after creation, so those attributes are ignored to avoid permanent drift.

#### `iam.tf`: unchanged from `main`
- **What:** The Lambda role and its six managed policies (`AWSLambdaVPCAccessExecutionRole`, `AWSLambdaRole`, `CloudWatchFullAccess`, `AmazonSQSFullAccess`, `AmazonS3FullAccess`, `AmazonSESFullAccess`) are identical to the previous environment.
- **Why:** A least-privilege version was tried first (the code only uses SES), then reverted at the owner's request to keep the new account like for like. Tightening it later is a safe follow-up because the API only calls SES.

#### `sa.tf`: CI service account policy
- **What:** The policy used by the CI user/role is scoped to the actual app and API bucket ARNs, CloudFront invalidation on the distribution ARN, and `lambda:UpdateFunctionCode` and `lambda:InvokeFunction` on the API function ARN.
- **Why:** Previously it used wildcards across resources. Deployment only needs to upload files, invalidate the cache and update one function.

#### `ses.tf`: email identity
- **What:** All three SES resources (domain identity, DKIM, MAIL FROM) use `count = local.has_domain ? 1 : 0`, and references are indexed `[0]`.
- **Why:** SES identities require a real domain and DNS records. Without a domain (current dev state) they are skipped instead of failing the plan. Outbound email will not work until the domain is configured.

#### `db.tf`: Aurora
- **What:** `engine_version = "15.17"` on the cluster (the version the previous environment ran), `deletion_protection = true`, and `ignore_changes = [availability_zones, engine_version]` so RDS minor upgrades and zone changes do not show as drift. `auto_minor_version_upgrade` is left at its default (on), as before. The subnet group name and the hardcoded availability zones are unchanged.
- **Why:** Without a version Terraform now picks 17.x, which differs from the previous environment. Pinning the same major version keeps behaviour identical and makes the data restore a same-version restore. A cluster cannot be downgraded in place, so moving from 17.9 to 15.17 needed a replacement (`terraform apply -replace=aws_rds_cluster.pgsql -replace='aws_rds_cluster_instance.pgsql[0]'`, after turning deletion protection off and enabling skip-final-snapshot for that one run).

#### `variable.tf`
- **What:** New `permissions_boundary_arn` (string, default `null`).
- **Why:** Optional permissions boundary applied to the bastion role (and the CI role in `ci-role`); nothing changes when it is unset.

#### `bastion.tf` (new): database access host (dev only)
- **What:** A `t3.nano` Amazon Linux 2023 instance (AMI from the public SSM parameter, `ignore_changes = [ami]`) in the first sorted App subnet, created only when `target_env == "dev"`. It has an IAM role with `AmazonSSMManagedInstanceCore`, an instance profile, IMDSv2 required, and an encrypted gp3 root volume. Its own security group has no inbound rules and allows HTTPS outbound only (for the SSM endpoints). It also carries the LZA `App` security group. Outputs `bastion_instance_id`.
- **Why:** Aurora is in the private Data subnets, so developers (for example with DBeaver) need a way in. Using SSM Session Manager port forwarding means no open ports, no SSH keys and no key rotation, and access is controlled by IAM and logged. Reusing the `App` security group, which already reaches the `Data` group on 5432 for the API Lambda, avoids editing an LZA-managed security group. A `make db-tunnel` target uses it. See section 10. **Status:** the instance registers with SSM (`Online`) but sessions and commands do not arrive, so the tunnel does not work yet (see the finding in section 10).

#### `restore.tf` and `restore-lambda/` (new): one-off data restore
- **What:** A Lambda `ehpr-<env>-restore` inside the VPC, created only with `-var enable_restore=true` (default `false`). `restore-lambda/` holds the handler, `package.json` and `build.sh`, which builds `restore.zip` (git-ignored) with the RDS CA bundle.
- **Why:** The database has no network path from a laptop, so data is loaded from inside the VPC. See section 12.1. It is removed again after use.

#### `ci-role/` (new)
- **What:** A separate Terraform root defining the GitHub OIDC deploy role `ehpr-<env>-github-deploy`, its trust policy (repo and environment condition), its inline `deploy` permissions, and `import` blocks for the manually created dev role. It also grants the EC2 (instances and security groups) and IAM instance-profile permissions needed to manage `bastion.tf` (the EC2 actions are on `*` and could be tightened), and `secretsmanager:GetSecretValue`/`DescribeSecret` on `secret:/*/<env>/*` so Terraform can read the secrets.
- **Why:** The pipeline needs a role to assume before it can run Terraform. That role cannot be created by the same pipeline, so it is managed separately and applied by an administrator. Keeping it as code makes permission changes reviewable. See section 5.

### 2.2 Makefile and workflows

- **`db-tunnel` target:** `make db-tunnel DB_ENDPOINT=<aurora endpoint>` starts an SSM port-forwarding session to the bastion and exposes the database on `localhost:5454`. The older `open-db-tunnel` (SSH over SSM) is kept.
- **Project code (`LZ2_PROJECT=bcbwlp` to `LZA_PROJECT=a6ec23`):** It builds the state bucket name `terraform-remote-state-a6ec23-<env>`, so it must match the new account.
- **Bucket suffix:** `APP_SRC_BUCKET` and `API_SRC_BUCKET` end in `-a6ec23`. S3 bucket names are global across all AWS accounts, and the original names were taken (`BucketAlreadyExists`), so the project code makes them unique. Terraform and the deploy targets read the same variables, so they stay in sync.
- **Backend config:** `region = "ca-central-1"` is now required by the backend, and `use_lockfile = true` replaces `dynamodb_table`, which is deprecated and needs an extra DynamoDB table.
- **`.github/workflows/zap-scan.yml` (new):** OWASP ZAP scan of each environment (section 13). `pr-zap-prod.yml` only had its action version bumped.
- **Workflows (`deploy-dev|test|prod.yml`, `pr-check-terraform.yml`):** Read `AWS_SA_ROLE_ARN_LZA`, `AWS_ACCOUNT_ID_LZA` and `CLOUDFRONT_ID_LZA`. New secrets with a suffix let the old account's secrets remain until cut-over, and nothing breaks if both exist. `tf-discard-run.yml` and `README.md` only carry the renamed project code and `LZA` wording.

### 2.3 Secrets in Secrets Manager (`terraform/secrets.tf`)

- **What:** the database password, Slack webhook URL and JWT secret are read with `aws_secretsmanager_secret_version` instead of `aws_ssm_parameter`, using the same names (`/ehpr/<env>/postgres/password`, `/slack/alerts_webhook_url`, `/jwt_secret`). The Keycloak settings and the update-confirmation flag stay in SSM because they are configuration. `terraform/ci-role` gained `ReadSecrets` (`secretsmanager:GetSecretValue`/`DescribeSecret` on `secret:/*/<env>/*`).
- **Why:** Secrets Manager is the AWS store meant for credentials (access policies, audit, rotation support), while Parameter Store holds configuration. The app is unchanged because Terraform still injects the values as Lambda environment variables.
- **Migrating:** the dev secrets were copied from the old SSM parameters; the SSM parameters for the three secrets are no longer read and can be deleted.

### 2.4 API (`apps/api/src/ormconfig.ts`)

- **What:** `ssl` is now driven by a `DB_SSL` environment variable: `off` (default, as on `main`), `require` (encrypted, certificate not verified) or `verify` (encrypted, certificate verified against the bundled RDS CA file `apps/api/src/database/certs/rds-global-bundle.pem`). `nest-cli.json` copies the bundle into `dist`, and `terraform/api.tf` sets `DB_SSL = "verify"` on the Lambda.
- **Why:** Aurora PostgreSQL 17 enforced SSL and the Lambda failed with `no pg_hba.conf entry ... no encryption`. On the current 15.17 cluster `rds.force_ssl` is `0`, so SSL is optional, but the Lambda still encrypts and verifies the server so a parameter or version change cannot break the app or expose traffic. Local development stays unencrypted.
- **Refreshing the bundle:** download `https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem` over the file when AWS rotates CAs.

## 3. Prerequisites

- AWS access to the account (SSO role with admin for the first apply), AWS CLI v2, Terraform >= 1.10, Node 22 and Yarn 4 (via the repo's `yarnPath`), `zip`, `make`.
- **Secrets Manager** secrets (plain strings) must exist for the environment: `/ehpr/<env>/postgres/password`, `/ehpr/<env>/slack/alerts_webhook_url`, `/ehpr/<env>/jwt_secret`.
- **SSM parameters** (configuration, not secret) must exist: `/ehpr/<env>/keycloak_auth_url`, `keycloak_realm`, `keycloak_client_id` and `/ehpr/<env>/mail/enable_update_confirmation`.
- Create a secret without a trailing newline, for example `printf '%s' "$VALUE" > f; aws secretsmanager create-secret --name /ehpr/<env>/jwt_secret --secret-string file://f`. A trailing newline changes the value and would change the database password Terraform sets.
- Behind Zscaler: set `ca_bundle` in `~/.aws/config` to the system CA file (`/etc/ssl/certs/ca-certificates.crt`).

## 4. Running Terraform for an environment

```bash
aws sso login --profile <profile> --use-device-code
export AWS_PROFILE=<profile>
export ENV_NAME=dev            # dev | test | prod

make plan                      # writes backend.hcl and terraform.tfvars, inits, plans
make deploy-infra              # apply (auto-approve)
```

Without a custom domain (while the ACM certificate is pending), pass an empty domain:

```bash
make init-tf
terraform -chdir=terraform plan  -var 'domain='
terraform -chdir=terraform apply -var 'domain='
```

The first deploy needs the state bucket `terraform-remote-state-a6ec23-<env>` to exist.

### Custom domain
1. Request the certificate in `us-east-1` for the environment domain (for example `dev.ehpr.gov.bc.ca`).
2. Have the owner of `ehpr.gov.bc.ca` DNS add the ACM validation CNAME (shown in the ACM console).
3. Once the certificate is `ISSUED`, run Terraform without `-var 'domain='`. This also creates the SES identity; add the DKIM and MAIL FROM DNS records it outputs.

## 5. GitHub deploy role (OIDC)

The GitHub Actions workflows assume `ehpr-<env>-github-deploy` through the account's GitHub OIDC provider. The trust policy only allows `repo:bcgov/ehpr2:environment:<env>`.

It is defined in `terraform/ci-role/` and **applied manually by an administrator**, never by the pipeline it serves:

```bash
cd terraform/ci-role
terraform init -reconfigure \
  -backend-config="bucket=terraform-remote-state-a6ec23-dev" \
  -backend-config="key=ci-role/terraform.tfstate" \
  -backend-config="region=ca-central-1" \
  -backend-config="use_lockfile=true"
terraform plan  -var environment=dev -var state_bucket=terraform-remote-state-a6ec23-dev
terraform apply -var environment=dev -var state_bucket=terraform-remote-state-a6ec23-dev
```

- The dev role was first created by hand; the config imports it (`import` blocks), so the first plan shows an in-place update at most, not a recreate.
- For `test` and `prod`, use the matching bucket and `-var environment=...`; the state key stays `ci-role/terraform.tfstate` inside each environment's bucket.
- No account ID is committed; it comes from the caller identity.

Then set the GitHub environment secrets (suffix `_LZA`) for each environment:

| Secret | Value |
|---|---|
| `AWS_SA_ROLE_ARN_LZA` | `role_arn` output of the apply above |
| `AWS_ACCOUNT_ID_LZA` | the target account ID |
| `CLOUDFRONT_ID_LZA` | `terraform -chdir=terraform output` distribution id |

## 6. Deploying the code

CI does this on push (`deploy-dev.yml`, `deploy-test.yml`, `deploy-prod.yml`). Manually:

```bash
make build-web build-api       # builds the app and the API zip
make deploy-app deploy-api     # sync to S3 / update the Lambda
make deploy-app-manual         # also invalidates CloudFront
```

`make build-api` strips dev dependencies; run `yarn install --immutable` before building again.

## 7. Verifying

```bash
URL=https://<distribution>.cloudfront.net
curl -s -o /dev/null -w '%{http_code}\n' $URL/                 # 200
curl -s -o /dev/null -w '%{http_code}\n' $URL/api/v1/version   # 200
curl -s -o /dev/null -w '%{http_code}\n' $URL/api/v1/registrants  # 403 without login
```

## 8. Known issues and open items

- The Terraform PR check fails while the ACM certificate is `PENDING_VALIDATION`.
- Keycloak client `EHPR` must allow the CloudFront (or final) URL as redirect URI and web origin; login is untested (see section 14).
- Migrations ran successfully against the empty 15.17 database when the Lambda started, and dev data was restored (section 12). A real form submission and the data endpoints behind Keycloak login are still untested.
- `test` and `prod` still need their deploy role (`terraform/ci-role`), `_LZA` secrets, Secrets Manager secrets, SSM parameters and `SCAN_URL`.
- The old SSM parameters for the three secrets (`postgres/password`, `slack/alerts_webhook_url`, `jwt_secret`) are no longer read and can be deleted.
- Clean-up after the migration: revoke the temporary access key for the old account and delete the local database dump (it contains personal information).
- The Aurora master password comes from Secrets Manager and is therefore stored in Terraform state (and the Lambda environment holds the secrets as plain environment variables); keep the state bucket private.
- **The bastion tunnel does not work yet.** SSM sessions and Run Command are blocked (section 10). Waiting for the platform team to allow `ssmmessages`/`ec2messages` through the central egress or provide a database access pattern.
- The bastion only exists in dev; `test` and `prod` have no database access host yet. The dev `ci-role` has been re-applied with the bastion and secrets permissions; do the same for other environments.
- The `deploy-api` target hardcodes the function name `ehpr-$(ENV_NAME)-api`.

## 9. Troubleshooting

| Symptom | Fix |
|---|---|
| `SSL validation failed` from the AWS CLI | Add `ca_bundle` to the profile in `~/.aws/config` (Zscaler). |
| `InvalidGrantException` / expired session | `aws sso logout`, then `aws sso login --use-device-code`. |
| `Failed to install provider ... EOF` | Retry, or `GODEBUG=http2client=0 terraform init`. |
| `BucketAlreadyExists` | Bucket names are global; keep the `-a6ec23` suffix. |
| API 500 `no pg_hba.conf entry ... no encryption` | The Lambda needs `DB_SSL` set (`verify` or `require`). |
| Plan shows the Lambda environment or `master_password` changing after creating a secret | The secret value has a trailing newline. Rewrite it with `printf '%s'` (see section 3). |
| Plan shows `web_acl_id` or `kms_key_id` drift | Expected; LZA manages them, the config ignores them. |

## 10. Connect to the database (dev bastion)

`terraform/bastion.tf` creates a `t3.nano` Amazon Linux 2023 instance in an App subnet, dev only. It has no inbound rules and no SSH keys; access is through SSM Session Manager. It carries the LZA `App` security group, which already reaches the `Data` group on 5432.

```bash
aws sso login --profile <profile> --use-device-code && export AWS_PROFILE=<profile>
make db-tunnel DB_ENDPOINT=<aurora cluster endpoint>   # forwards localhost:5454
```

Then connect DBeaver (PostgreSQL) to `localhost:5454` with the DB user and password, and `ssl=true`, `sslmode=require`. The role that applies this needs the EC2 and instance-profile permissions in `terraform/ci-role`; re-apply that config first.

### Known issue: SSM sessions do not reach the bastion

Findings from testing in dev (December 2026):

- The bastion shows `Online` in SSM, but `aws ssm start-session` never opens the local port and `send-command` stays `Pending` / `Delayed`. The agent registers but its message channels (`ssmmessages`, `ec2messages`) do not work.
- The App subnets route `0.0.0.0/0` through a Transit Gateway (central egress). The VPC only has S3 and DynamoDB gateway endpoints, no SSM interface endpoints. The channels are most likely blocked or not allowed by that path. This was not confirmed from the agent's own logs.
- **Creating the SSM interface endpoints (`ssm`, `ssmmessages`, `ec2messages`) is not possible:** an organization service control policy explicitly denies `ec2:CreateVpcEndpoint` in this account, even for the admin SSO role. The endpoint code was removed.
- `session-manager-plugin` must be installed locally (`sudo dpkg -i session-manager-plugin.deb`) for `make db-tunnel`; this is not the cause of the problem above.

Needed from the platform team: allow `ssmmessages.ca-central-1.amazonaws.com` and `ec2messages.ca-central-1.amazonaws.com` (443) through the central egress for the Dev App subnets, or provide shared endpoints or an approved database-access pattern (bastion, VPN or similar). The database also needs TCP 5432 reachable from wherever developers connect.

Until then, the connection steps above cannot be used. For loading data in the meantime see section 12.1, which runs inside the VPC and needs no tunnel.

## 11. Parity with the previous (ASEA) environment

The live dev environment in the old account (`208435673806`) was compared with the new LZA dev account.

**Identical:** API Lambda (runtime, handler, memory, timeout, environment variable keys), HTTP API with `$default` stage, CloudFront (origins, four behaviors, cache policies, viewer functions, 404 page), the two S3 buckets and their versioning, the Aurora cluster (15.17, `db.t3.medium`, single instance, 3-day backups, window `09:00-11:00`, deletion protection), the Lambda role policies, the CloudFront origin access identity, and the App to Data security group ports (5432, 1433, 1521, 5439, 3306).

**Intentional differences**

| Difference | Reason |
|---|---|
| VPC, subnet and security group names and CIDRs | LZA naming and addressing. |
| Bucket names end in `-a6ec23` | S3 names are global and the old ones are taken. |
| S3 ownership controls, public access block, default encryption, TLS-only policy | LZA guardrails. Terraform declares them so state matches. |
| CloudFront WAF, log retention (731 days) and log KMS key | Applied by LZA; Terraform ignores them. |
| CloudFront alias and certificate, SES | Not created until `domain` is set (certificate pending validation). |
| Dev bastion host and `ci-role` | New. The bastion's SSM channel is blocked (section 10). |
| Secrets read from Secrets Manager (3 of 7 values) | Credentials belong in Secrets Manager; the other values stay in SSM (section 2.3). |
| `DB_SSL=verify` on the Lambda | Encrypted, certificate-verified database connection (section 2.4). |

**In the old account only (not migrated):** the `ehpr-dev-db-backup` cluster (14.22, not in the repo Terraform), SES verified test addresses, a leftover `ehpr-dev-cron` log group, and the SSM parameters `ches/*`, `export/passcode`, `mail_recipients` and `ses_ip`, which neither the Lambda nor Terraform read.

## 12. Migrating data from the old database

The new database starts empty apart from the schema TypeORM creates at Lambda start (and the seeded `health_authorities`). The old dev database is a PostgreSQL 15 cluster, so a data-only dump restores into the same major version.

```bash
# dump (old account), data only; schema and migration history come from the new DB
pg_dump -h <host> -p <port> -U <user> -d ehpr --data-only --no-owner --no-privileges -T migrations -Fc -f ehpr-data.dump
```

Dev contained 4 data tables (`health_authorities`, `user`, `mass_email_record`, `submission`), well under 1 MB. The dump holds personal information: keep it in a private directory, never commit it, stage it only in an encrypted bucket, and delete it afterwards. If `health_authorities` is already seeded by a migration, exclude or truncate it before restoring to avoid duplicate-key errors. The restore step is pending a network path into the new database (section 10).

### 12.1 Restoring through the one-off Lambda

The database has no network path from a laptop (see section 10), so the restore runs inside the VPC. `terraform/restore.tf` defines a Lambda `ehpr-<env>-restore`, off by default (`enable_restore = false`). It reads a plain SQL data file from S3, connects with a verified TLS connection, and loads it in one transaction (rolled back on any error). It refuses a non-empty target unless `truncate` is true.

```bash
# 1. convert the custom-format dump to plain SQL (drops the migrations table)
pg_restore -l ehpr-data.dump | grep -v " migrations" > list.txt
pg_restore --data-only -L list.txt -f ehpr-data.sql ehpr-data.dump

# 2. build and create the Lambda
terraform/restore-lambda/build.sh
terraform -chdir=terraform apply -var 'domain=' -var enable_restore=true

# 3. stage the file, check, restore
aws s3 cp ehpr-data.sql s3://ehpr-dev-api-<project>/restore/ehpr-data.sql --sse AES256
aws lambda invoke --function-name ehpr-dev-restore --payload '{"action":"counts"}' --cli-binary-format raw-in-base64-out out.json; cat out.json
aws lambda invoke --function-name ehpr-dev-restore --payload '{"action":"restore","key":"restore/ehpr-data.sql","truncate":true}' --cli-binary-format raw-in-base64-out out.json; cat out.json

# 4. clean up: delete the S3 object and the local SQL, then remove the Lambda
aws s3 rm s3://ehpr-dev-api-<project>/restore/ehpr-data.sql
terraform -chdir=terraform apply -var 'domain='
```

Notes: the handler skips the psql-only `\restrict`/`\unrestrict` lines and `SET transaction_timeout` that a PostgreSQL 17 `pg_restore` writes, because the server is 15. Sequences are set by the dump (`health_authorities_id_seq`).

Dev was restored on 2026-12-14 (8 health authorities, 22 users, 28 mass email records, 18 submissions, matching the dump). The Lambda, staged object and local SQL were then removed.

## 13. Security scanning (OWASP ZAP)

`.github/workflows/zap-scan.yml` scans the deployed site of an environment with OWASP ZAP and opens or updates a GitHub issue with the findings (`<env> - ZAP Baseline Report` or `<env> - ZAP Full Scan Report`). It does not block merges.

| Trigger | What runs |
|---|---|
| Pull request | Passive baseline scan of dev. |
| After a deploy (`Deployment to aws dev/test/prod environment`) | Passive baseline scan of the environment that was deployed, only if the deploy succeeded. |
| Manual (**Actions → ZAP Scan → Run workflow**) | You choose the environment (`dev`, `test`, `prod`) and the scan type: `baseline` (passive) or `full` (adds active attacks; use with care on prod). |

**Target URLs** are an environment variable named `SCAN_URL` on each GitHub environment (`dev`, `test`, `prod`), so the workflow has no hardcoded URLs and the same name is used everywhere. The scan job runs in the environment it scans and reads `vars.SCAN_URL`. Set them under *Settings → Environments → (environment) → Environment variables*, or with the CLI:

```bash
gh variable set SCAN_URL --env dev  --body "https://<dev-cloudfront-domain>"
gh variable set SCAN_URL --env test --body "https://<test-cloudfront-domain>"
gh variable set SCAN_URL --env prod --body "https://<prod-cloudfront-domain>"
```

Because the job runs in the environment, that environment's protection rules apply: `prod` requires a reviewer to approve before a prod scan (including after a prod deploy) starts.

An environment without `SCAN_URL` is skipped with a notice. Only `dev` has one today; `test` and `prod` have not been deployed to the new account. For now the URLs are the CloudFront domains (`terraform output public_url`); switch the variables to the real domains once the certificates are validated.

Notes:
- The deploy-triggered scans use GitHub's `workflow_run` trigger, which only fires from the default branch, so they start after this work is merged to `main`. Pull request and manual runs work from the branch.
- Ignored rules live in `.zap/rules.tsv`.
- Older versions of the ZAP actions (v0.12.0) fail at the report artifact upload. The workflows use `action-baseline@v0.15.0` and `action-full-scan@v0.13.0`. The manual `pr-zap-prod.yml` workflow was bumped to the same full-scan version.
- The dev baseline scan reported a vulnerable JS library, missing or permissive CSP directives (`unsafe-eval`, `unsafe-inline`) and missing cross-origin headers (COEP, COOP, CORP). These are tracked in the generated issue and have not been triaged.

## 14. Keycloak login (redirect URI)

Login uses an external Keycloak and the web app reads three values at **build time** (`NEXT_PUBLIC_KC_URL`, `NEXT_PUBLIC_KC_REALM`, `NEXT_PUBLIC_KC_CLIENT_ID`) plus the redirect URI (`NEXT_PUBLIC_KC_REDIRECT_URI`), all from the GitHub environment variables. The API gets `KC_URL`, `KC_REALM` and `KC_CLIENT_ID` from SSM (`/<project_code>/<env>/keycloak_*`).

| Setting | Dev value (GitHub environment `dev`) |
|---|---|
| `KC_URL` | `https://common-logon-test.hlth.gov.bc.ca/auth` |
| `KC_REALM` | `moh_applications` |
| `KC_CLIENT_ID` | `EHPR` |
| `KC_REDIRECT_URI` | `https://dev.ehpr.gov.bc.ca/login` (custom domain) |

Until the custom domain and certificate exist, the site is only reachable on its CloudFront URL (`terraform output public_url`), and Keycloak rejects a login from a URL that is not registered on the client (`Invalid parameter: redirect_uri`).

**Steps to enable login on the CloudFront URL**

1. Get the URL: `terraform -chdir=terraform output -raw public_url` (for example `d1z5soag378uza.cloudfront.net`).
2. Ask the owner of the Keycloak client (the team that administers `EHPR` in realm `moh_applications`, usually through the Common Hosted Single Sign-on / Common Logon request process) to add to client `EHPR`:
   - Valid redirect URIs: `https://<cloudfront-domain>/login` (and `https://<cloudfront-domain>/*` if post-logout redirects are used, because the app sends `post_logout_redirect_uri = <origin>/login`).
   - Web origins: `https://<cloudfront-domain>`.
3. Point the build at that URL by changing the `dev` GitHub environment variable `KC_REDIRECT_URI` to `https://<cloudfront-domain>/login` (Settings > Environments > dev > Variables), or `gh variable set KC_REDIRECT_URI --env dev --body https://<cloudfront-domain>/login`.
4. Rebuild and deploy the web app (push the `dev` tag, or run the dev deployment workflow) so the new value is compiled in. Changing the variable alone has no effect on the already deployed site.
5. Open the CloudFront URL, go to `/login` and sign in with a user whose email is in the `user` table (restored from the old environment).
6. When the custom domain `dev.ehpr.gov.bc.ca` is live, set `KC_REDIRECT_URI` back to `https://dev.ehpr.gov.bc.ca/login` and redeploy. Keep both redirect URIs on the Keycloak client during the transition.

For `test` and `prod`, repeat the same steps with their own client redirect URIs and environment variables. Local development keeps `http://localhost:3000/login`.

**Checking it worked:** after login the browser calls `/api/v1/registrants` with a bearer token and returns 200 instead of 403. The users and submissions restored in section 12 should then be visible.
