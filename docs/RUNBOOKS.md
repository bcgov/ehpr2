# Runbooks

Operational procedures for the EHPR application. Replace `<env>` with `dev`, `test` or `prod`. Commands assume you have logged in to the right AWS account:

```bash
aws sso login --profile <profile> --use-device-code
export AWS_PROFILE=<profile> AWS_REGION=ca-central-1
```

Behind a TLS-inspecting proxy, set `ca_bundle` in `~/.aws/config` (`/etc/ssl/certs/ca-certificates.crt`).

## Index

1. [Deploy a change](#1-deploy-a-change)
2. [Roll back a deployment](#2-roll-back-a-deployment)
3. [Read logs and investigate errors](#3-read-logs-and-investigate-errors)
4. [Change or rotate a secret](#4-change-or-rotate-a-secret)
5. [Run a database migration](#5-run-a-database-migration)
6. [Back up and restore the database](#6-back-up-and-restore-the-database)
7. [Move data between databases](#7-move-data-between-databases)
8. [Custom domain and certificate](#8-custom-domain-and-certificate)
9. [Change CI permissions](#9-change-ci-permissions)
10. [Bring up a new environment](#10-bring-up-a-new-environment)
11. [Keycloak login problems](#11-keycloak-login-problems)
12. [Security scan findings and dependency alerts](#12-security-scan-findings-and-dependency-alerts)
13. [Run the app locally](#13-run-the-app-locally)
14. [Quick fixes](#14-quick-fixes)

## 1. Deploy a change

1. Merge the pull request to `main`. This deploys dev automatically.
2. Check the run: GitHub > Actions > "Deployment to aws dev environment".
3. Smoke test:
   ```bash
   URL=https://<distribution>.cloudfront.net      # terraform -chdir=terraform output public_url
   curl -s -o /dev/null -w '%{http_code}\n' $URL/                  # 200
   curl -s -o /dev/null -w '%{http_code}\n' $URL/api/v1/version    # 200, shows the build id
   ```
4. Promote: check out the commit you want, then `make tag-test comment="..."`. After testing, `make tag-prod version=vX.Y.Z` and approve the run in GitHub.

Infrastructure only: `make plan` then `make deploy-infra` with the environment variables set (see LZA-MIGRATION section 4). Review the plan first.

## 2. Roll back a deployment

The deploy always builds the commit that the tag points to, so rolling back means deploying an older commit.

1. Find the last good commit or release tag.
2. `git checkout <good commit or tag>`, then `make tag-<env>` (for prod: `make tag-prod version=<existing version>`). This force-moves the tag and redeploys.
3. Confirm with `/api/v1/version`.

Fast Lambda-only rollback (no Terraform): rebuild the previous version's zip and run `make deploy-api ENV_NAME=<env>`.

Database migrations are not rolled back by redeploying. If a migration must be undone, run `yarn workspace @ehpr/api migration:revert` against the database from a place that can reach it (see section 7) before redeploying the older code. Prefer fixing forward.

## 3. Read logs and investigate errors

| Need | Command |
|---|---|
| Live API logs | `aws logs tail /aws/lambda/ehpr-<env>-api --follow --format short` |
| Last 30 minutes | `aws logs tail /aws/lambda/ehpr-<env>-api --since 30m` |
| Error lines only | `aws logs tail /aws/lambda/ehpr-<env>-api --since 1h \| grep '"level":"error"'` |
| API Gateway access logs | CloudWatch log group of the API (see `terraform/api.tf`) |

Common causes:

| Symptom | Cause and fix |
|---|---|
| 502 or 504 from `/api/*` | Lambda crashed or timed out (30 s). Look for stack traces; check the database is available. |
| `no pg_hba.conf entry ... no encryption` | `DB_SSL` is missing on the Lambda. Set `verify` (Terraform `api.tf`). |
| `self-signed certificate` / certificate errors | The bundled RDS CA file is missing from the package or out of date (section 14). |
| `connect ETIMEDOUT` to the database | Security group or subnet change; the `App` group must reach the `Data` group on 5432. |
| 403 on `/api/v1/registrants` | Normal without login. After login it means the user's email is missing from the `user` table or has no role. |
| 500 right after a new migration | Look for `QueryFailedError` in the logs; the migration failed at start. |

## 4. Change or rotate a secret

Secrets Manager (`/ehpr/<env>/...`): `postgres/password`, `slack/alerts_webhook_url`, `jwt_secret`. SSM (configuration): `keycloak_auth_url`, `keycloak_realm`, `keycloak_client_id`, `mail/enable_update_confirmation`.

```bash
# update a secret without a trailing newline
printf '%s' "$NEW_VALUE" > /tmp/v && \
  aws secretsmanager put-secret-value --secret-id /ehpr/<env>/jwt_secret --secret-string file:///tmp/v; shred -u /tmp/v

# update an SSM parameter
aws ssm put-parameter --name /ehpr/<env>/keycloak_realm --type String --overwrite --value '<value>'

# apply: the Lambda reads these values as environment variables at apply time
make plan && make deploy-infra
```

- **Database password:** `terraform apply` also sets the Aurora master password to the new value, and the Lambda gets it in the same apply. Do this when traffic is low; the API fails for a moment between the two updates.
- **JWT secret:** changing it signs everybody out.
- Never paste a secret value into a ticket, chat or PR. Check the plan before applying: it must only show the changes you expect.

## 5. Run a database migration

Migrations are TypeORM files in `apps/api/src/migration` and run automatically when the Lambda starts.

1. Create locally: `make migration-generate name=<Name>` (local Docker database, see section 13). Review the generated SQL.
2. Open a PR; the API checks run the migrations against a test database.
3. After deploy, confirm in the Lambda logs that the migration ran and the API started.

The Lambda user is the Aurora master user, so migrations can change the schema.

## 6. Back up and restore the database

Aurora keeps automated backups (3 days in dev, 14 in prod) and the cluster has deletion protection on.

```bash
# manual snapshot before a risky change
aws rds create-db-cluster-snapshot --db-cluster-identifier ehpr-<env>-db \
  --db-cluster-snapshot-identifier ehpr-<env>-manual-$(date +%Y%m%d-%H%M)

# list snapshots and restore points
aws rds describe-db-cluster-snapshots --db-cluster-identifier ehpr-<env>-db \
  --query 'DBClusterSnapshots[].[DBClusterSnapshotIdentifier,SnapshotCreateTime]' --output table
```

Restoring creates a **new** cluster (`restore-db-cluster-from-snapshot` or `restore-db-cluster-to-point-in-time`) with the same engine version. To use it, point Terraform at it or import it. Restoring over the live cluster is not possible. Involve the platform team for a production restore.

Replacing the cluster through Terraform needs deletion protection off and a final snapshot decision. Do not do this in prod without a fresh manual snapshot.

## 7. Move data between databases

The database has no network route from a laptop, so database work runs inside the VPC. The one-off restore Lambda in `terraform/restore.tf` loads a plain SQL data file from S3.

1. Dump the source (custom format), then convert it:
   ```bash
   pg_dump -h <host> -U <user> -d ehpr --data-only --no-owner --no-privileges -T migrations -Fc -f ehpr-data.dump
   pg_restore -l ehpr-data.dump | grep -v " migrations" > list.txt
   pg_restore --data-only -L list.txt -f ehpr-data.sql ehpr-data.dump
   ```
2. Build and create the Lambda: `terraform/restore-lambda/build.sh`, then `terraform -chdir=terraform apply -var 'domain=' -var enable_restore=true`.
3. Stage and run:
   ```bash
   aws s3 cp ehpr-data.sql s3://ehpr-<env>-api-a6ec23/restore/ehpr-data.sql --sse AES256
   aws lambda invoke --function-name ehpr-<env>-restore --payload '{"action":"counts"}' --cli-binary-format raw-in-base64-out out.json; cat out.json
   aws lambda invoke --function-name ehpr-<env>-restore --payload '{"action":"restore","key":"restore/ehpr-data.sql","truncate":true}' --cli-binary-format raw-in-base64-out out.json; cat out.json
   ```
4. Clean up: delete the S3 object, `shred -u` every local copy of the dump and SQL, then `terraform apply` without `enable_restore` to remove the Lambda.

The dumps contain personal information: keep them in a private directory, never commit them, and delete them afterwards. For reads and ad hoc queries the same approach works with a small Lambda; a laptop tunnel via the dev bastion also works (`make db-tunnel`, LZA-MIGRATION section 10).

## 8. Custom domain and certificate

The certificate must be in `us-east-1` and `ISSUED` before Terraform will accept a `domain`.

1. Request: `aws acm request-certificate --region us-east-1 --domain-name <domain> --validation-method DNS`.
2. Read the validation record: `aws acm describe-certificate --region us-east-1 --certificate-arn <arn> --query 'Certificate.DomainValidationOptions[0].ResourceRecord'`.
3. Add that CNAME in the DNS zone that actually serves the domain. For `dev.ehpr.gov.bc.ca` that zone is a Route 53 hosted zone in the old ASEA account (`dev.ehpr.gov.bc.ca`), delegated from `ehpr.gov.bc.ca`. Each AWS account gets its own validation record, so the old account's record does not validate a new certificate.
4. Wait for status `ISSUED`. ACM stops after 72 hours (`VALIDATION_TIMED_OUT`); then request a new certificate.
5. Apply without `-var 'domain='`: this adds the CloudFront alias and the SES identity.
6. Add the SES DKIM and MAIL FROM records Terraform outputs to the same DNS zone.
7. Cut over: point the domain's A (alias) record to the new CloudFront distribution. This stops the old site serving that name.
8. Set `KC_REDIRECT_URI` back to the domain and redeploy (section 11).

## 9. Change CI permissions

```bash
cd terraform/ci-role
terraform init -reconfigure \
  -backend-config="bucket=terraform-remote-state-a6ec23-<env>" \
  -backend-config="key=ci-role/terraform.tfstate" \
  -backend-config="region=ca-central-1" -backend-config="use_lockfile=true"
terraform plan  -var environment=<env> -var state_bucket=terraform-remote-state-a6ec23-<env>
terraform apply -var environment=<env> -var state_bucket=terraform-remote-state-a6ec23-<env>
```

Run this as an administrator, review the plan (it edits the role the pipeline uses), then re-run the failed pipeline.

## 10. Bring up a new environment

For `test` or `prod` in the LZA account:

1. Platform: confirm the VPC, subnets and `App`/`Data` security groups for the environment exist (names in `terraform/network.tf`) and the state bucket `terraform-remote-state-a6ec23-<env>` exists.
2. Create the secrets and parameters (section 4 list) under `/ehpr/<env>/`.
3. Apply `terraform/ci-role` (section 9) and note the `role_arn` output.
4. Create the GitHub environment secrets and variables (CICD section 5) and `SCAN_URL`.
5. First infrastructure apply with an empty domain: `terraform -chdir=terraform apply -var 'domain='`.
6. Push the environment tag to deploy the code; smoke test (section 1).
7. Domain, certificate and Keycloak redirect (sections 8 and 11).
8. Load data if needed (section 7).

## 11. Keycloak login problems

| Symptom | Fix |
|---|---|
| `Invalid parameter: redirect_uri` at login | The URL is not registered on Keycloak client (`KC_CLIENT_ID`). Ask the client owner to add `https://<host>/login` as a valid redirect URI and `https://<host>` as a web origin. |
| Redirect goes to the wrong host | `KC_REDIRECT_URI` is compiled into the web build. Change the GitHub environment variable and redeploy the web app. |
| Login works but API returns 403 | The user's email is not in the `user` table, or their role is not `Admin` or `User`. |

Details: LZA-MIGRATION section 14.

## 12. Security scan findings and dependency alerts

- **ZAP:** read the issue `<env> - ZAP Full Scan Report`. Fix findings in code or response headers (`terraform/cloudfront/response.js`), or add a justified rule to `.zap/rules.tsv`. Run a manual scan from Actions > ZAP Scan; use `full` on prod only with approval.
- **Dependabot:** `gh api repos/bcgov/ehpr2/dependabot/alerts --paginate` lists alerts. Upgrade with `yarn up -E <package>` or a root `resolutions` entry, run the API and web checks, then merge. Alerts for packages that are not in `yarn.lock` any more close by themselves.
- **CodeQL / SonarCloud:** fix on the PR; the quality gate must pass.

## 13. Run the app locally

```bash
make start-local-db        # PostgreSQL in Docker
make app-local             # API and web in watch mode (see Makefile)
make start-keycloak        # local Keycloak for login
make api-unit-test
make api-integration-test
make accessibility-test    # needs the built web app served on :3000
```

Local settings use `http://localhost:3000/login` as the redirect URI and no database SSL (`DB_SSL` unset).

## 14. Quick fixes

| Need | Command |
|---|---|
| Clear the CloudFront cache | `aws cloudfront create-invalidation --distribution-id <id> --paths '/*'` |
| Refresh the RDS CA bundle | download `https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem` to `apps/api/src/database/certs/rds-global-bundle.pem`, commit, deploy |
| Terraform state lock stuck | make sure no apply is running, then `terraform -chdir=terraform force-unlock <lock id>` |
| Terraform provider download fails | `GODEBUG=http2client=0 terraform init` |
| AWS CLI certificate errors | set `ca_bundle` in `~/.aws/config` (TLS-inspecting proxy) |
| SSO session expired | `aws sso logout`, then `aws sso login --use-device-code` |
| Open the dev database from a laptop | `make db-tunnel`, then connect to `localhost:5454`; see LZA-MIGRATION section 10 |
