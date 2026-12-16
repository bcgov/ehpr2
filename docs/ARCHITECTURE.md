# Architecture

EHPR is a web application for health-care professionals to register their interest and availability. It is a static Next.js front end plus a NestJS API on AWS Lambda, backed by Aurora PostgreSQL, and signs users in through an external Keycloak.

## 1. Repository layout

| Path | Contents |
|---|---|
| `apps/web` | Next.js app, built as a static export (`apps/web/out`) and served from S3. |
| `apps/api` | NestJS API. Runs on Lambda in AWS (`src/lambda.ts`) and as a normal server locally. TypeORM migrations in `src/migration`. |
| `packages/common` | Shared TypeScript code and types used by web and API. |
| `terraform/` | All AWS infrastructure for one environment. |
| `terraform/ci-role/` | Separate Terraform root for the GitHub deploy role (applied by an administrator). |
| `terraform/restore-lambda/` | Source of the one-off data restore Lambda. |
| `.github/workflows/` | CI/CD pipelines (see [CICD.md](CICD.md)). |
| `Makefile` | Build, deploy and local-development commands used by developers and by the pipelines. |

## 2. System context

```mermaid
flowchart LR
  user([Health-care professional])
  admin([Ministry user / admin])
  subgraph aws[AWS account - ca-central-1]
    app[EHPR web + API]
  end
  kc[Keycloak<br/>external, OIDC]
  ses[Amazon SES<br/>outbound email]
  slack[Slack<br/>alert webhook]

  user -->|submits form| app
  admin -->|signs in, views registrants| app
  admin -->|OIDC login| kc
  app -->|verifies token| kc
  app -->|confirmation / mass email| ses
  app -->|error alerts| slack
```

## 3. AWS architecture

```mermaid
flowchart TB
  browser([Browser])
  devr([Developer])
  subgraph edge[Edge]
    cf[CloudFront distribution<br/>WAF attached by LZA Firewall Manager]
  end
  subgraph acct[LZA account - ca-central-1]
    s3[(S3 web bucket<br/>ehpr-env-app-dist-a6ec23)]
    apigw[API Gateway HTTP API]
    subgraph vpc[VPC Dev - LZA managed]
      subgraph app[App subnets]
        fn[Lambda ehpr-env-api<br/>NestJS, Node 22]
        bastion[Dev bastion t3.nano<br/>SSM only]
      end
      subgraph data[Data subnets]
        db[(Aurora PostgreSQL 15.17<br/>1 instance)]
      end
    end
    ses[Amazon SES]
    sm[Secrets Manager<br/>DB password, JWT secret, Slack webhook]
    ssm[SSM Parameter Store<br/>Keycloak settings, flags]
    cw[CloudWatch Logs]
  end
  kc[Keycloak]

  browser -->|HTTPS| cf
  cf -->|"/* , /_next/*, /img/*  via OAI"| s3
  cf -->|"/api/*"| apigw
  apigw --> fn
  fn -->|TLS verified, port 5432| db
  devr -->|SSM Session Manager port forward| bastion
  bastion -->|TLS, port 5432| db
  fn --> ses
  fn --> cw
  browser -->|OIDC login| kc
  fn -->|token verification| kc
  sm -.->|read at terraform apply| fn
  ssm -.->|read at terraform apply| fn
```

### Components

| Component | Notes |
|---|---|
| **CloudFront** | Four behaviours: default and `/_next/*`, `/img/*` to the S3 origin (origin access identity); `/api/*` to API Gateway with caching disabled. A managed WAF web ACL is attached by LZA, so Terraform ignores `web_acl_id`. An optional custom domain and ACM certificate (in `us-east-1`) are only used when `domain` is set. |
| **S3 web bucket** | Private, versioned, AES256, public access blocked, TLS-only policy, readable only by the CloudFront OAI. |
| **API Gateway** | HTTP API with a `$default` stage and a proxy route to the Lambda. |
| **Lambda `ehpr-<env>-api`** | NestJS via the serverless adapter, 2 GB memory, in the App subnets with the LZA `App` security group. Runs TypeORM migrations when it starts. Configuration comes from environment variables set by Terraform. |
| **Aurora PostgreSQL** | Cluster `ehpr-<env>-db`, engine 15.17, one `db.t3.medium` instance in the Data subnets, deletion protection on, automated backups kept 3 days (14 in prod). The `Data` security group allows 5432 from the `App` group. The Lambda uses `DB_SSL=verify` with the bundled RDS CA. |
| **SES** | Domain identity, DKIM and MAIL FROM, only when `domain` is set. |
| **Secrets** | Database password, JWT secret and Slack webhook are in Secrets Manager; Keycloak settings and the update-confirmation flag are in SSM. Terraform reads them and passes them to the Lambda as environment variables. |
| **Dev bastion** | SSM-only host, dev only. Reach the database with `make db-tunnel` (see LZA-MIGRATION section 10). |

## 4. Request flows

### Public form submission

```mermaid
sequenceDiagram
  participant B as Browser
  participant CF as CloudFront
  participant S3 as S3
  participant API as API Gateway + Lambda
  participant DB as Aurora
  participant SES as SES

  B->>CF: GET /
  CF->>S3: static page (via OAI)
  S3-->>B: HTML/JS
  B->>CF: GET /api/v1/captcha
  CF->>API: forwarded
  API-->>B: captcha
  B->>CF: POST /api/v1/submission
  CF->>API: forwarded
  API->>DB: store submission
  API->>SES: confirmation email
  API-->>B: confirmation id
```

### Admin sign-in and data access

```mermaid
sequenceDiagram
  participant B as Browser
  participant KC as Keycloak
  participant API as Lambda API
  participant DB as Aurora

  B->>KC: redirect to login (client and realm configured per environment)
  KC-->>B: redirect to /login with code
  B->>KC: exchange code for token
  B->>API: GET /api/v1/registrants (Bearer token)
  API->>API: AuthGuard validates token, RoleGuard checks role
  API->>DB: query registrants
  API-->>B: data
```

Public endpoints are `/version`, `/captcha`, `POST /submission` and `POST /registrants/unsubscribe`. Every other endpoint needs a Keycloak token and a role (`Admin` or `User`).

## 5. Network

- The VPC, subnets and security groups are owned by the LZA platform team; Terraform only looks them up (`network.tf`).
- Lambda and bastion use the `Dev-App-A/B` subnets and the `App` security group. Aurora uses `Dev-Data-A/B` and the `Data` security group.
- Outbound internet traffic (Keycloak, Slack, SES endpoints) goes `0.0.0.0/0` through a Transit Gateway central egress. The VPC has only S3 and DynamoDB gateway endpoints, and an SCP forbids creating other VPC endpoints.
- There is no public path to the database. Developers cannot connect from a laptop today; data work uses a Lambda inside the VPC (see RUNBOOKS).

## 6. Data

- One database `ehpr` with tables `submission`, `user`, `health_authorities`, `mass_email_record` and the TypeORM `migrations` table.
- Schema changes are TypeORM migrations in `apps/api/src/migration`, applied automatically when the Lambda starts (`migrationsRun: true`).
- Submissions contain personal information. Treat any export or dump as sensitive.

## 7. Security controls

| Area | Control |
|---|---|
| Transport | CloudFront HTTPS; S3 denies non-TLS; database connection is TLS with certificate verification. |
| Access to S3 | Public access blocked; only the CloudFront OAI can read the web bucket. |
| Authentication | Keycloak OIDC for staff; JWT guard and role guard in the API; captcha and IP throttling on the public form. |
| Edge protection | WAF managed by LZA Firewall Manager. |
| Secrets | Secrets Manager (credentials) and SSM (configuration); nothing sensitive in the repository. |
| CI access | GitHub OIDC; the deploy role only trusts `repo:bcgov/ehpr2:environment:<env>`. No long-lived AWS keys. |
| Scanning | CodeQL, SonarCloud, Dependabot, OWASP ZAP (see CICD.md). |

## 8. Environments

| | dev | test | prod |
|---|---|---|---|
| Trigger | push to `main` or tag `dev` | tag `test` | tag `prod` |
| GitHub environment | `dev` | `test` | `prod` (required reviewer) |
| State bucket | `terraform-remote-state-a6ec23-dev` | `...-test` | `...-prod` |
| Domain | `dev.ehpr.gov.bc.ca` (certificate pending) | `test.` | `ehpr.gov.bc.ca` |
| Bastion | yes | no | no |
| Status in LZA account | deployed | not yet | not yet |

Naming: resources are `ehpr-<env>-<name>`; S3 buckets get the `-a6ec23` suffix because bucket names are global.
