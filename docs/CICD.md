# CI/CD

All automation is GitHub Actions in `.github/workflows/`. Deployments authenticate to AWS with GitHub OIDC (no stored AWS keys) and run in a GitHub **environment** (`dev`, `test`, `prod`).

## 1. Overview

```mermaid
flowchart LR
  dev([Developer]) -->|push branch, open PR| pr[Pull request]
  pr --> checks{{PR checks}}
  checks -->|API, web, common, a11y,<br/>Terraform, CodeQL, Sonar, ZAP| review[Review and merge to main]
  review -->|push to main| depdev[Deploy dev]
  tagdev[tag dev] --> depdev
  tagtest[tag test] --> deptest[Deploy test]
  tagprod[tag prod] -->|reviewer approval| depprod[Deploy prod]
  depdev --> zapdev[ZAP scan dev]
  deptest --> zaptest[ZAP scan test]
  depprod --> zapprod[ZAP scan prod]
```

## 2. Pull request checks

| Workflow | Runs when | What it does |
|---|---|---|
| `pr-check-api.yml` | PR touching `apps/api` or `packages/common` | Format check, build common, lint, unit tests, integration tests (`make api-integration-test`, with a test database) and build. |
| `pr-check-common.yml` | PR touching `packages/common` | Format check, lint, test and build the shared package. |
| `pr-check-web.yml` | PR touching `apps/web` or `packages/common` | Format check, build common, lint, test and build. |
| `pr-check-web-a11y.yml` | PR touching `apps/web` | Builds the static site, serves it and runs the accessibility tests; on failure it comments the results on the PR. |
| `pr-check-terraform.yml` | PR touching `terraform/**` | Assumes the dev deploy role, builds the web and API artifacts and runs `make plan` (no apply). Fails if the plan fails, for example while the ACM certificate is not issued. |
| `zap-scan.yml` | every PR | OWASP ZAP full (active) scan of dev; opens or updates a GitHub issue. Does not block merging. |
| CodeQL, SonarCloud | every PR | Code scanning and quality gate. |
| Dependabot | continuous | Dependency security alerts and update PRs. |

## 3. Deployment

Deployments are triggered by pushing a tag, or by pushing to `main` for dev.

| Workflow | Trigger | Environment | Role secret |
|---|---|---|---|
| `deploy-dev.yml` | push to `main`, or tag `dev` | `dev` | `AWS_SA_ROLE_ARN_LZA` |
| `deploy-test.yml` | tag `test` | `test` | `AWS_SA_ROLE_ARN_LZA` |
| `deploy-prod.yml` | tag `prod` | `prod` (needs reviewer approval) | `AWS_SA_ROLE_ARN_LZA` |

The secret has the same name in each GitHub environment but a different value.

```mermaid
sequenceDiagram
  participant GH as GitHub Actions
  participant AWS as AWS (OIDC role)
  participant TF as Terraform
  participant S3 as S3 buckets
  participant L as Lambda
  participant CF as CloudFront

  GH->>GH: checkout, yarn install
  GH->>AWS: assume ehpr-env-github-deploy via OIDC
  GH->>GH: make build-web (Next.js static export)
  GH->>GH: make build-api (NestJS zip, production deps)
  GH->>TF: make plan, make deploy-infra
  TF->>AWS: create or update infrastructure
  GH->>S3: make deploy-app (sync web files)
  GH->>S3: make deploy-api (upload api.zip)
  GH->>L: update-function-code from S3
  GH->>CF: invalidate cache
```

Steps in each deploy workflow:

1. Check out the code and install dependencies.
2. Configure AWS credentials by assuming the deploy role.
3. `make pre-build`, `make build-web` (web variables such as `NEXT_PUBLIC_KC_*` come from the GitHub environment), `make build-api`.
4. Run Terraform: `make plan`, `make deploy-infra` (apply), then `make deploy-app` and `make deploy-api`.
5. Scan: the `ZAP Scan` workflow starts after a successful deploy.

Terraform creates the Lambda with a placeholder package; the pipeline then uploads the real code, and Terraform ignores code changes so later applies never revert it.

### Release commands

```bash
make tag-dev  comment="what is being tested"   # deploy the current commit to dev
make tag-test comment="..."                      # deploy to test
make tag-prod version=v1.2.3                     # tag the release and deploy to prod
```

These force-push the tag, so each deploy runs from the commit you are on. Check out the commit or release you intend to deploy first.

## 4. Security scanning

`zap-scan.yml` runs OWASP ZAP against the `SCAN_URL` variable of each GitHub environment.

| Trigger | Scan |
|---|---|
| Pull request | full scan of dev |
| After a deploy workflow succeeds | full scan of the environment just deployed |
| Manual (Actions > ZAP Scan > Run workflow) | environment and type (`full` by default, or `baseline`) chosen by you |

Results open or update an issue titled `<env> - ZAP Baseline Report` or `... Full Scan Report`. The deploy-triggered scans only run once the workflow is on the default branch. `pr-zap-prod.yml` is an older manual full scan of the old production URL.

## 5. GitHub configuration

| Where | Name | Purpose |
|---|---|---|
| Environment secrets (`dev`, `test`, `prod`) | `AWS_SA_ROLE_ARN_LZA` | ARN of the deploy role (`role_arn` output of `terraform/ci-role`). |
| | `AWS_ACCOUNT_ID_LZA` | Target AWS account ID. |
| | `CLOUDFRONT_ID_LZA` | Distribution to invalidate. |
| | `KC_SECRET` | Keycloak client secret passed to the web build. Note it is compiled into the browser bundle; see LZA-MIGRATION section 14. |
| Environment variables | `KC_URL`, `KC_REALM`, `KC_CLIENT_ID`, `KC_REDIRECT_URI`, `FEATURE_MASS_EMAIL` | Web build settings. |
| | `SCAN_URL` | Target of the ZAP scan. |
| Environment `prod` | required reviewer | Approval gate for prod deploys and scans. |

The old (ASEA) secrets without the `_LZA` suffix remain until cut-over.

## 6. The deploy role

`ehpr-<env>-github-deploy` is defined in `terraform/ci-role/` and applied manually by an administrator, because the pipeline cannot create the role it needs. Its trust policy only allows `repo:bcgov/ehpr2:environment:<env>`, and its permissions cover the Terraform state bucket, the app buckets, CloudFront, Lambda, API Gateway, RDS, SES, logs, the bastion and read access to secrets. Change permissions in `terraform/ci-role/main.tf` and re-apply (RUNBOOKS section 9).

## 7. Local equivalents

| Task | Command |
|---|---|
| Build the web app | `make build-web` |
| Build the API zip | `make build-api` (strips dev dependencies; run `yarn install --immutable` afterwards) |
| Plan or apply | `make plan`, `make deploy-infra` with `ENV_NAME` and AWS credentials set |
| Upload code manually | `make deploy-app deploy-api` |
