# فَوْح تقني · Fawh Tech — Dar Al-Oud on AWS

Manara Cloud Computing Hackathon (December 2026). Team: سعدون فهيد · محمد هضيبان · عبدالله سفر الشهري.

Migration of the Dar Al-Oud store (Madinah oud, bakhoor, perfume and dates) from a single office PC to a
highly available AWS architecture, **without changing a single line of the store's code** (Replatform),
plus a responsible-AI assistant for the owner, Abu Khalid.

**Live store:** https://d37jr0u0jz71pl.cloudfront.net

## Architecture

Customer → **CloudFront** (HTTPS, only entry point) → **ALB** (rejects any request without CloudFront's secret header)
→ **2–4 EC2 t3.micro** in two Availability Zones (Auto Scaling, no SSH, IMDSv2) → **RDS MySQL Multi-AZ** (private subnets).
Product images: **S3** through CloudFront Origin Access Control.
Secrets: **SSM Parameter Store** (SecureString). Monitoring: **CloudWatch alarms → SNS email**.

AI assistant: **Lambda** in the private subnets → **Amazon Bedrock (Nova 2 Lite)** + **Bedrock Guardrails**,
reaching Bedrock, SSM, SNS and S3 through **VPC endpoints** (no internet, no NAT Gateway).

## Repository

| Path | What it does |
| --- | --- |
| `infra/01_foundation_network_db.sh` | VPC (2 AZs), security groups, IAM role, secrets, S3 images, RDS Multi-AZ, data load, least-privilege DB users |
| `infra/02_app_tier.sh` | Launch Template, ALB + secret header, Auto Scaling 2–4, CloudFront + OAC, scaling policy, Ramadan schedule, alarms |
| `infra/03_ai_assistant.sh` | Guardrail, VPC endpoints, least-privilege Lambda role, Lambda deployment |
| `app/userdata.sh` | Boot script of every store server (reads secrets at boot, runs gunicorn under systemd) |
| `ai/lambda_function.py` | `describe` (product descriptions in id/tr/ur), `report` (weekly report, 3 checks), `approve` (human approval) |
| `tests/load.py`, `tests/failover.sh` | The "Ramadan night replay": load test and server stop |
| `docs/evidence/` | Screenshots taken from the AWS account |

All scripts run from **AWS CloudShell** with the user's own session. **No access keys, passwords or secrets are stored
in this repository**: passwords are generated at run time and kept in Parameter Store.

## Measured results (8 December 2026)

| Test | Result |
| --- | --- |
| Load: 30 concurrent users for 10 minutes | 55,805 requests (about 93 per second); 98.9% answered 200 |
| One server stopped during the load | Replacement launched by Auto Scaling 2 seconds later |
| Scale-out under load | 2 → 4 servers (two per AZ) by the request-count policy |
| Errors | 1.1% (502/504/timeouts) while a server was stopped abruptly under load |
| Shopping cart during the failure | Kept (signed session cookie shared by all servers) |
| Side doors | CloudFront 200 · ALB direct: blocked · S3 direct: 403 |
| Guardrail test | "Ajwa dates cure diabetes" + customer email → blocked |
| AI descriptions | 90 written (30 products × 3 languages), 0 blocked |
| Weekly report | READY_FOR_REVIEW, 0 unverified numbers, approved by a human |

## Responsible AI

1. Numbers come from SQL on a view without customer names or emails; the model never calculates.
2. Amazon Nova writes the text.
3. Bedrock Guardrails: medical claims denied, PII anonymized, card numbers blocked, prompt attacks blocked.
4. Code checks every number in the report against the data.
5. A human approves before anything reaches Abu Khalid.

## Cleanup

Delete in this order: CloudFront distribution, Auto Scaling group, ALB and target group, Lambda and VPC endpoints,
RDS (disable deletion protection first), S3 bucket, security groups, VPC, IAM roles, SSM parameters `/fawh/*`.
