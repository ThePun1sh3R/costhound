# AWS checks on a real account

Which AWS checks the real-AWS smoke test (`scripts/real-aws-smoke.sh`) plants and proves on a live account, and why the rest can't be proven there. It was built on a Free-plan test account in eu-north-1; prices are AWS Price List prices for eu-north-1, read on 2026-12-12. The last column lists the moto e2e scripts (`make e2e`) or unit tests that cover each check.

| Status | Checks |
|---|---|
| planted-now | 56 |
| planted-aged | 36 |
| too-expensive | 5 |
| blocked-by-free-plan | 41 |
| cannot-plant-purchase | 4 |
| covered-only-by-moto-e2e | 3 |
| other | 6 |
| total | 151 |

What the statuses mean:

- **planted-now**: the smoke test creates it, scans, and must find it; a *soft* one is reported NOT SEEN instead of failing when CloudWatch is late. The row starts with the stage (`--stage`) and the scan (u0 or u1); both are explained under Stages.
- **planted-aged**: can be planted, but only proves itself after N days; the row says what must stay up.
- **too-expensive**: plantable, but over about $0.50 an hour (price in the row).
- **blocked-by-free-plan**: the Free plan doesn't include the service or denies the action.
- **cannot-plant-purchase**: needs a purchase or a commitment.
- **covered-only-by-moto-e2e**: driven by AWS's own billing or analysis, which a test can't produce.
- **other**: the reason is in the row.

## Stages

Run it from the repo root after `make build`, on an account you own (default region eu-north-1, `SMOKE_REGION` changes it):

`scripts/real-aws-smoke.sh <profile> <account-id> --stage network,data --yes`

Without `--yes` (or `SMOKE_CONFIRM=yes`) it checks the account ID, prints the plan and the cost estimate below, and creates nothing. Prices are list prices while the resources are up; a Free-plan account pays them from its credits.

| Stage | Must find | Soft (u0) | $/hour | One-off | Minutes alone |
|---|---|---|---|---|---|
| core | u1: stopped-instance, unattached-ebs, old-snapshots, idle-ip, log-retention, idle-load-balancer, nat-no-s3-endpoint (old-instance-type and gp2-to-gp3 on a t2.micro where the region and plan allow one). u0: nat-no-routes. Then the fix bundle (when the signing key is on the machine) runs costhound's own apply.sh scripts for the disk, the IP and the load balancer: the IP is released; the disk and the load balancer are under a day old, so their fixes ask for a decision (exit 4) and the cleanup deletes them | cost-hub (u1, account state) | 0.09 | 0 | 20 |
| network | u1: paid-s3-endpoint, idle-classic-lb, flow-logs-duplicate, waf-unused-web-acl, r53-unused-health-check, empty-hosted-zone | endpoint-extra-zones, idle-endpoint, idle-nat, quiet-classic-lb | 0.17 | 0 | 35 |
| compute | u1: ec2-graviton, gp2-to-gp3, public-ipv4-in-use, ec2-detailed-monitoring, spot-candidate-nonprod, lambda-timeouts, lambda-x86, fargate-x86, unused-ami (piops-to-gp3 and lambda-errors where the account allows them) | idle-ec2, idle-attached-ebs | 0.07 | 0.20 (Lambda, where the account runs 20 calls at once; inside its free tier) | 45 |
| data | u1: custom-metrics, unused-secret, ecr-cleanup, s3-abort-mpu, s3-versions-no-expiry, dynamodb-no-autoscaling, backup-orphans, efs-no-mount-targets, disabled-kms-key, cloudtrail-duplicate, log-ingest, lightsail-waste, api-cache-unused, elasticache-extended-support, elasticache-redis-to-valkey | idle-dynamodb, dynamodb-table-class, idle-efs, idle-elasticache | 0.12 | 0.05 (custom metrics) | 40 |
| rds | u1: rds-graviton, rds-extended-support, rds-orphan-snapshot, rds-multiaz-nonprod | idle-rds (idle-rds-replica where a third instance is allowed) | 0.10 | 0 | 75 |
| eks | u1: empty-eks-cluster | - | 0.10 | 0 | 35 |
| search | u1: opensearch-extended-support | idle-opensearch | 0.09 | 0 | 55 |

`--stage all`: 56 checks (44 must be found, 12 soft), plus 4 that a Free plan account refuses and the run reports SKIPPED (old-instance-type, piops-to-gp3, lambda-errors, idle-rds-replica); about 105 minutes and about $1.55 at list price; the typical worst case, when every wait runs long, is about $2.58 (an estimate, not a cap). The slow stages (rds, eks, search) are created first and waited for last, so they overlap.

Lambda on a Free plan account: a function gets at most 512 MB and the account runs 5 calls at once. lambda-errors needs its failed calls to cost $5 a month, about 20,000 s of them at 512 MB, which takes about 68 minutes five at a time; so compute makes the failing function only where the account runs 20 or more calls at once (130 calls of 180 s, then it waits for 112 errors, at most 40 minutes; still short then, it is SKIPPED with the count). The timeout function (110 calls of 1 s) proves lambda-timeouts and lambda-x86 on any plan. RDS on a Free plan account: two DB instances at once. The PostgreSQL one and the one to snapshot start first; once the snapshot's source is deleted, the Multi-AZ one is made, so rds takes about 75 minutes; the read replica would be a third and is reported SKIPPED.

- **u0 / u1**: the scan that judges the check. u0 runs with `-usage-days 0`, so the idle checks judge minutes-old resources; u1 runs with `-usage-days 1`, so fresh resources are too young for the idle checks and the checks those would take over are judged instead. Both scans pass `-no-cost-explorer` (no $0.01 Cost Explorer requests) and `-no-history`.
- **Soft**: the check needs CloudWatch's first datapoints for a resource minutes old. The u0 scan is retried (6 tries, 150 s apart, when a stage with soft checks runs); one still not seen is reported as NOT SEEN with the reason, not as a failure.
- **SKIPPED**: when the account's plan, a quota or the region refuses a create, the run names the checks and AWS's answer and goes on. The Free plan refuses a paid-only service with an AccessDenied that names a service control policy; that counts as the plan. Any other error, a bad request (ValidationException, InvalidParameter) or any other AccessDenied included, is SKIPPED (ERROR) and fails the run.
- **Result**: SMOKE PASS when every must-find of the chosen stages was found. SMOKE PASS (partial: N of 44 must-finds proven, M skipped) when something was skipped or a soft check wasn't seen, with the list. SMOKE FAIL when a planted resource is missing, a scan never gave a usable report (broken JSON or the wrong plan on its last try), a planted resource has no result, a step errored, or nothing was found at all.
- **Cleanup**: on success, failure, Ctrl-C, TERM or a closed terminal, everything the run created is deleted, with retries. A create that is running when you press Ctrl-C, send TERM or close the terminal finishes first, so what it made is deleted too; once the cleanup starts, Ctrl-C can't stop it. Its output also goes to `.e2e/real-cleanup.log`, so a closed terminal or pipe loses nothing.
- **Proof**: AWS is asked three ways whether anything is left: each tracked resource by its ID; by name what the tag index can't show (IAM roles, Lightsail, and Route 53 and S3 before their tags are on); and everything carrying the run's tag (EC2 by state, the rest through the Resource Groups Tagging API, in the region and in us-east-1; when the run stopped less than 2 minutes after a create, an empty answer is asked again, and an ARN is taken as already checked only when it holds the exact ID or name of a tracked resource). Anything left is printed with the command that deletes it, and `.e2e/real-undo-<run>.txt` lists everything the run made or was about to make. Free leftovers are named: the custom metrics (CloudWatch has no delete; they expire), the KMS key (7 days pending deletion, not billed), service-linked roles AWS makes on first use, and the default RDS and ElastiCache subnet groups.

## Aged run

`--aged --yes` plants the six checks below and leaves them running. It copies `real-undo-<run>.txt` and `real-aged-<run>.txt` from `.e2e/` to `SMOKE_RECORD_DIR` (default `~/.local/share/costhound-smoke`). Both `--check-aged` and `--cleanup` accept a run ID or the corresponding file path. Set the same `SMOKE_RECORD_DIR` on later runs if you override it. The undo and plant records in that directory let you resume from another worktree.

Run `--check-aged <run> --keep-later --yes` on day 1 (allow about 26 hours for AWS metrics) and day 30. It scans unread due checks in separate windows with `-usage-days 1`, `30` or `91`, depending on what is due. CloudWatch retains 1-minute data for 15 days and 5-minute data for 63 days. The stale-table check reads 90 full UTC days plus today using daily sums. Day 0 only shows what is due later.

On an early pass with `--keep-later`, the script deletes the billable resources it just proved, verifies they are gone and records the completed checks. It keeps the alarm, table and free supporting resources for the next read. On day 91 it reads the remaining checks and runs full cleanup and proof. Omit `--keep-later` to clean up the whole plant after any successful read. A failed read keeps the plant, saves the report JSON and stderr beside the plant record, and prints the cleanup command. Use `--cleanup <run> --yes` to delete without scanning. Omitting `--yes` shows the plan.

### Picked (planted by `--aged`)

| Check | Due (days) | Stay-up cost | What is planted |
|---|---|---|---|
| `quiet-api-cache` | 1 | ~$0.48/day | Regional REST API with a 0.5 GB cache, method caching enabled and no requests |
| `fargate-oversized` | 1 | ~$0.65/day plus ~$0.12/day if public IPv4 is needed | One settled 0.5 vCPU/1 GiB task with a small CPU and memory load. Uses a default VPC subnet and assigns a public IPv4 for the public image pull only if the subnet routes out through an internet gateway. |
| `quiet-load-balancer` | 1 | ~$0.57/day | Internal ALB with a listener and exactly one IP target on an unused private address in its own VPC. The check counts registered targets regardless of health. |
| `idle-provisioned-concurrency` | 1 | ~$0.05/day | 128 MB Lambda version, provisioned concurrency 1, never invoked. Planted last and skipped if AWS refuses the allocation because of the account quota. |
| `orphan-alarm` | 30 | $0 within the 10 free alarms | Standard-resolution CloudWatch alarm on a never-launched InstanceId (INSUFFICIENT_DATA) |
| `dynamodb-stale-ondemand` | 91 | $0 | Empty PAY_PER_REQUEST table with no reads or writes |

Budget about **$1.85 for the first day** using the estimates above, then **$0** once the four billable resources are removed. Verify the eu-north-1 prices and free alarm capacity before planting.

### Rejected (still planted-aged in the table below; not in `--aged`)

| Check | Why not in this aged run |
|---|---|
| `nat-cross-az` | two NAT gateways plus ~8 GB/day (~$5 in two days alone) |
| `nlb-cross-zone` | NLB hourly fee plus 12–16 GB/day through it |
| `nat-share-nonprod` | two NAT gateways for days |
| `dynamodb-ondemand-steady` | needs steady traffic priced above provisioned |
| `idle-dynamodb-index` | GSI at ≥$1/month for ~90 days |
| `dynamodb-autoscaling-floor` | autoscaling minimum ~$10/month above use for 15 days |
| `aurora-serverless-pause` | Aurora Serverless v2 ACU hourly for 14 days |
| `idle-ecs-service` | Fargate plus ALB for 16 days |
| `ecs-cluster-overprovisioned` | three EC2 container instances for 15 days |
| `elasticache-oversized` | non-burstable node for 31 days |
| `rds-oversized` | non-burstable class (e.g. db.m5.xlarge); Free-plan instance caps |
| `rds-piops-to-gp3` | Free plan refuses io1 |
| `s3-cold-standard-bucket` | 1 TiB in S3 Standard for 32 days |
| `s3-standard-no-tiering` | 1 TiB in S3 Standard |
| `efs-provisioned-throughput` | ≥2 MiB/s provisioned plus a mounted client |
| `idle-resolver-endpoint` | ~$0.25/hour |
| `idle-osi-pipeline` | ~$0.24/hour |
| `idle-mq` | mq.t3.micro broker for 15 days (TODO-PRICE exact broker-hour rate) |
| `idle-opensearch-serverless` | minimum OCUs above zero |
| `stale-synthetics-canary` | failing canary runs for 31 days |
| `idle-sagemaker-notebook` | ml.t3.medium for 30 days; may also be Free-plan blocked |
| `opensearch-oversized` | ~$0.30/hour |
| `idle-db-cluster` | Aurora writer hourly through the long window |
| `aurora-storage-config` | Aurora cluster cost for a $20/month change |
| `ebs-provisioned-performance` | needs ≥$5/month of extra IOPS for 15 days |
| `eks-overrequested` | EKS control plane ~$0.10/hour |
| `eks-nodegroup-underused` | EKS plus 2+ Free Tier nodes |
| `idle-rds-proxy` | RDS Proxy plus a DB instance |
| `burstable-surplus-credits` | t3.small unlimited burning CPU for 8 days (surplus credit charges) |
| `off-hours` | Team; 14–28 days of patterned busy/idle load |

### Candidates for review

Each estimate covers a separate plant stopped at the end of its own window. Costs are pre-credit USD and use the rates in this doc, the repository's [AWS pricing tables](../internal/pricing), and its [Fargate fallback rates](../internal/inventory/ecs_idle_pro.go). Where a regional rate is missing, the estimate uses a us-east-1 reference or explicit assumption, marked `TODO-PRICE`. Hourly charges use 24 hours per day and monthly charges use 730 hours per month. Minor API requests, logs and traffic are excluded unless listed. “Yes” in the Free plan column means the doc records no block and the required resource or a small equivalent appears in a normal stage. “Unknown” means the doc gives no answer for the required configuration.

| Check | Days | AWS Free plan | Cost for the window | Suggestion |
|---|---:|---|---|---|
| `orphan-alarm` | 30 | Yes | $0 within the 10 free standard-resolution alarms | Picked. |
| `nat-cross-az` | 2 | Yes, NAT and EC2 are planted | ~$6.22 using two NATs at $0.045/h, two public IPv4s, one t3.micro with a root disk and 16 GB of processing plus one cross-AZ leg. `TODO-PRICE` regional rates. | No, the network traffic and gateways alone consume the budget. |
| `nlb-cross-zone` | 2 | Unknown for this NLB setup | ~$2.31–$2.35 at $0.0225/h plus $0.006 per GB-equivalent NLCU for 24–32 GB and two t3.micro targets with disks. `TODO-PRICE` NLCU dimensions and regional rates. | No, two healthy targets and steady traffic make it more involved. |
| `nat-share-nonprod` | 2 | Yes, NAT and EC2 are planted | ~$6.06 using two NATs, two public IPv4s, two t3.micro clients with disks and about 4 GB of processing. `TODO-PRICE` regional rates. | No, two gateways and clients for one check. |
| `quiet-load-balancer` | 1 | Yes, ALB is planted in the core stage | ~$0.55 for an internal ALB at $0.0225/h. `TODO-PRICE` regional rate and LCU usage. | Picked with a single unused IP target. |
| `dynamodb-stale-ondemand` | 91 | Yes, DynamoDB is planted | ~$0 for an empty table with no requests, backups or streams. | Yes, keep the check for a long run with almost no marginal cost. |
| `dynamodb-ondemand-steady` | 91 | Yes, DynamoDB is planted | At least ~$14.96 in excess spend at $5/month. `TODO-PRICE` add the provisioned-equivalent spend and storage for the chosen workload. | No, three months of metered traffic. |
| `idle-dynamodb-index` | 90 | Unknown for the GSI setup | At least ~$2.96 in index charges at $1/month. `TODO-PRICE` base table and writes. | No, three months and deliberate writes to seed the index. |
| `dynamodb-autoscaling-floor` | 15 | Unknown for DynamoDB auto scaling | At least ~$4.93 in excess provisioned capacity at $10/month. `TODO-PRICE` add the capacity the workload needs and storage. | No, the excess alone nearly uses the budget. |
| `idle-provisioned-concurrency` | 1 | Unknown for provisioned concurrency under the account's Lambda quota | ~$0.05 for one 128 MB x86 config at the rate above. | Yes, keep it in the picked run and verify the plan quota before a live plant. |
| `aurora-serverless-pause` | 14 | Unknown for Serverless v2 | ~$20.16 at 0.5 ACU × 336 h × an assumed $0.12/ACU-h. `TODO-PRICE` regional ACU rate, storage and I/O. | No, two weeks at a chargeable minimum. |
| `idle-ecs-service` | 16 | Yes, Fargate and ALB are planted | ~$13.38 for one 0.25 vCPU/0.5 GiB Fargate task plus an internal ALB using the fallback rates. `TODO-PRICE` regional rates and any LCU or IPv4 charges. | No, the ALB alone costs ~$8.64 over the window. |
| `ecs-cluster-overprovisioned` | 15 | Yes, EC2 is planted, subject to capacity quota | ~$12.18 for three t3.micro instances with 8 GiB gp3 roots. `TODO-PRICE` regional rates and any public IPv4s. | No, three hosts for two weeks. |
| `fargate-oversized` | 1 | Yes, Fargate is planted | ~$0.60 for one Linux x86 task at 0.5 vCPU × $0.04048 and 1 GiB × $0.004445 per hour, plus ~$0.12 if public IPv4 is needed. `TODO-PRICE` regional rates. | Picked with one settled task. |
| `elasticache-oversized` | 31 | Unknown for a non-burstable node | `TODO-PRICE` 744 × non-burstable node-hour rate, plus traffic. | No, a month of non-burstable node charges. |
| `rds-oversized` | 2 | No for the proposed `db.m5.xlarge` under the Free-plan instance limits | At least ~$17.09 at $0.356/h for a single-AZ PostgreSQL db.m5.xlarge. `TODO-PRICE` regional instance and storage rates. | No, the proposed instance is outside the plan limits. |
| `rds-piops-to-gp3` | 2 | No, the doc records io1 refusal | ~$8.17 using $0.016/h for db.t4g.micro plus 100 GiB at $0.125 and 1,000 IOPS at $0.10 each per month. `TODO-PRICE` exact RDS io1 and regional rates. | No, requires io1. |
| `s3-cold-standard-bucket` | 32 | Unknown at 1 TiB, smaller S3 buckets are planted | At least ~$24.78 at $0.023/GiB-month. `TODO-PRICE` regional storage, ingest, requests and CloudWatch request metrics. | No, storage plus a month-long wait. |
| `s3-standard-no-tiering` | 1–2 | Unknown at 1 TiB, smaller S3 buckets are planted | ~$0.77–$1.55 at $0.023/GiB-month. `TODO-PRICE` regional storage, ingest and requests. | No, moving 1 TiB is disproportionate for this smoke run. |
| `efs-provisioned-throughput` | 2 | Yes, the data stage plants provisioned EFS at 1 MiB/s | ~$1.33 for 2 MiB/s at $6 per MiB/s-month plus a t3.micro client and root disk. `TODO-PRICE` regional rates and any EFS storage. | No for the first batch, it needs a mounted client and daily file activity. |
| `idle-resolver-endpoint` | 31 | Unknown, no Resolver endpoint result in the doc | ~$186 for 744 h at the doc's $0.25/h for two IPs. | No, the endpoint costs $6 a day with no queries. |
| `idle-osi-pipeline` | 2 | Unknown for OpenSearch Ingestion | ~$11.52 for 48 h at the doc's $0.24/h for one OCU. | No, twice the target budget for one check. |
| `idle-mq` | 15 | Unknown for Amazon MQ | `TODO-PRICE` 360 × mq.t3.micro broker-hour rate plus broker storage. | No, verify eligibility and the broker rate first. |
| `idle-opensearch-serverless` | 1 | Unknown for Serverless collections | ~$11.52 if the collection uses 2 OCUs at an assumed $0.24/OCU-h. `TODO-PRICE` regional rate and actual minimum by collection and redundancy settings. | No, the OCU minimum could exceed the budget in a day. |
| `stale-synthetics-canary` | 31 | Unknown, no Synthetics result in the doc | ~$0.04 for 31 daily runs in one location at the $0.0013/run rate noted in the [Synthetics loader](../internal/inventory/synthetics_pro.go). `TODO-PRICE` Lambda, logs and artifact storage. | No for the first batch, revisit after verifying eligibility. |
| `idle-sagemaker-notebook` | 30 | Unknown, the doc flags a possible block | `TODO-PRICE` 720 × ml.t3.medium notebook-hour rate plus attached storage. | No, the notebook stays up for a month. |
| `opensearch-oversized` | 2 | Unknown for the xlarge node, only t3.small.search is planted | At least ~$14.40 at the doc's $0.30/h, plus any EBS charges. `TODO-PRICE` exact node and storage rates. | No, uses the budget before storage. |
| `idle-db-cluster` | 1 | Unknown for the Aurora writer class | ~$1.75 if the writer is $0.073/h. `TODO-PRICE` exact Aurora writer rate, storage and background I/O. | No, verify the writer is available on the plan first. |
| `aurora-storage-config` | 2 | Unknown for the required Aurora setup | `TODO-PRICE` 48 × writer hourly rate plus storage and the I/O needed to reach the $20/month savings threshold. | No, the required I/O or instance cost depends on the workload. |
| `quiet-api-cache` | 1 | Yes, the data stage plants a 0.5 GB cache | ~$0.50 at $0.02/h for the cache and no client requests. `TODO-PRICE` regional rate. | Picked with method caching enabled. |
| `ebs-provisioned-performance` | 15 | Yes with gp3, which the compute stage plants. io1 is blocked. | ~$6.84 for a t3.micro, two 8 GiB gp3 volumes and 1,000 paid IOPS on the data volume at $0.005/IOPS-month. `TODO-PRICE` regional rates. | No, the small host and extra IOPS still exceed $5 over 15 days. |
| `eks-overrequested` | 1 | Yes, EKS control plane and Free Tier EC2 types are documented | ~$2.67 for EKS at $0.10/h plus a t3.micro and root disk. `TODO-PRICE` node sizing, Container Insights and regional rates. | No for the first batch, add when a node and Container Insights can be shared. |
| `eks-nodegroup-underused` | 1 | Yes for the listed Free Tier types, subject to quota | ~$7.04 for EKS plus two m7i-flex.large nodes at $0.09576/h with 8 GiB gp3 roots. `TODO-PRICE` regional rates and Container Insights. | No, two nodes push this above the batch budget. |
| `idle-rds-proxy` | 2 | Unknown for RDS Proxy, db.t4g.micro is planted | ~$2.21 for a two-vCPU proxy at an assumed $0.015/vCPU-h and a db.t4g.micro at $0.016/h. `TODO-PRICE` regional rates, storage and Secrets Manager. | No, confirm proxy availability and the vCPU minimum first. |
| `burstable-surplus-credits` | 8 | Unknown for t3.small in Unlimited mode, smaller T3 instances are planted | ~$19.52 for t3.small plus 8 GiB gp3 and continuous full CPU, assuming 1.6 surplus vCPU-h/h at $0.05/vCPU-h. `TODO-PRICE` region and actual load. | No, deliberate surplus credit burn makes it expensive. |
| `off-hours` | 14–28 | Yes for an EC2 fixture, with a CostHound Team scan | ~$3.79–$7.58 for a private t3.micro with an 8 GiB gp3 root running continuously and generating daily patterned load. `TODO-PRICE` regional and telemetry rates. | No, keep the scheduled Team scenario separate. |

## Every check

| Check | Plan | Status | How it is planted, or why not | moto e2e |
|---|---|---|---|---|
| `unattached-ebs` | free | planted-now | core, u1: 1 GiB gp2 volume, never attached | e2e-bundle.sh, e2e-moto.sh, e2e-pro30a.sh |
| `stopped-instance` | free | planted-now | core, u1: t3.micro launched, then stopped | e2e-bundle.sh, e2e-moto.sh, e2e-pro29x.sh |
| `idle-ip` | free | planted-now | core, u1: Elastic IP attached to nothing | e2e-bundle.sh, e2e-moto.sh, e2e-pro29n.sh |
| `old-snapshots` | free | planted-now | core, u1: snapshot of a 1 GiB volume that is then deleted (`-snapshot-age 0`) | e2e-bundle.sh, e2e-moto.sh, e2e-pro30a.sh |
| `gp2-to-gp3` | free | planted-now | compute, u1: gp2 root disk of the running t3.micro. core's t2.micro root counts too where the region and plan allow a t2; the Free plan refuses that launch and eu-north-1 offers no t2 | e2e-bundle.sh, e2e-moto.sh, e2e-pro29n.sh, e2e-pro29p.sh, e2e-pro29q.sh, e2e-pro29t.sh, e2e-pro29y.sh, e2e-pro30a.sh, e2e-pro30b.sh, e2e-pro30c.sh |
| `log-retention` | free | planted-now | core, u1: log group with no retention | e2e-bundle.sh, e2e-moto.sh, e2e-pro29u.sh |
| `idle-load-balancer` | free | planted-now | core, u1: ALB with a listener and an empty target group | e2e-bundle.sh, e2e-moto.sh |
| `nat-no-s3-endpoint` | free | planted-now | core, u1: NAT gateway in the default VPC, which has no S3 gateway endpoint | e2e-bundle.sh, e2e-moto.sh |
| `old-instance-type` | free | blocked-by-free-plan | the Free plan launches only Free Tier types (t3/t4g micro and small, c7i-flex.large, m7i-flex.large). core still tries a t2.micro and reports it SKIPPED with AWS's answer; eu-north-1 offers no t2/m4/c4/r4 anyway | e2e-bundle.sh, e2e-moto.sh, e2e-pro29t.sh, e2e-pro29x.sh, e2e-pro30a.sh, e2e-pro30c.sh |
| `ec2-graviton` | free | planted-now | compute, u1: running t3.micro (x86); in u0 idle-ec2 may take it, so it is judged in u1 | e2e-moto.sh, e2e-pro29p.sh, e2e-pro29x.sh, e2e-pro29y.sh, e2e-pro30a.sh, e2e-pro30c.sh |
| `idle-accelerator` | free | blocked-by-free-plan | Global Accelerator is not in the Free plan; it also needs a day of age | e2e-moto.sh, e2e-pro30a.sh |
| `piops-to-gp3` | free | blocked-by-free-plan | the Free plan refuses io1 ("not eligible for Free Tier"). compute still tries a 4 GiB io1 data disk with 100 IOPS on the running t3.micro and expects it where the plan allows; on the Free plan it is reported SKIPPED | e2e-bundle.sh, e2e-moto.sh, e2e-pro29q.sh |
| `io1-to-io2` | free | too-expensive | needs an io1 Multi-Attach volume of about 32,000 IOPS: $0.0684 per IOPS-month and $0.1311 per GB-month in eu-north-1 come to about $3.10 an hour | e2e-bundle.sh, e2e-moto.sh |
| `unused-secret` | free | planted-now | data, u1: Secrets Manager secret never read (`-secret-days 0`) | e2e-bundle.sh, e2e-moto.sh |
| `ecr-cleanup` | free | planted-now | data, u1: empty ECR repository with no lifecycle policy | e2e-bundle.sh, e2e-moto.sh |
| `lambda-x86` | free | planted-now | compute, u1: the Python function on x86_64 that times out (the same one as lambda-timeouts) | e2e-moto.sh |
| `s3-abort-mpu` | free | planted-now | data, u1: bucket with no lifecycle rule for incomplete multipart uploads | e2e-bundle.sh, e2e-moto.sh |
| `paid-s3-endpoint` | free | planted-now | network, u1: S3 interface endpoint in one subnet of the network stage's own VPC, which has no S3 gateway endpoint | e2e-bundle.sh, e2e-moto.sh |
| `old-cache-nodes` | free | other | eu-north-1 offers no previous-generation node type (cache.t2, m3, m4, r3, r4 have no price there); costhound's moto e2e covers it | e2e-moto.sh |
| `dynamodb-no-autoscaling` | free | planted-now | data, u1: provisioned table at 1 read and 11 write units (over the check's $5 a month floor), no auto scaling, read and written so idle-dynamodb doesn't take it | e2e-bundle.sh, e2e-moto.sh |
| `fast-snapshot-restore` | free | too-expensive | $0.784 per AZ-hour in eu-north-1, billed for at least an hour | e2e-pro30a.sh |
| `backup-orphans` | free | planted-now | data, u1: AWS Backup job of a 1 GiB volume, then the volume is deleted, so the recovery point's source is gone. A job that fails because IAM hasn't spread the new role's policy yet is started again (up to 5 jobs) | e2e-moto.sh, e2e-pro29p.sh |
| `efs-no-mount-targets` | free | planted-now | data, u1: EFS file system with no mount target (provisioned at 1 MiB/s, $6 a month, so it costs more than the $0.50 floor) | e2e-pro29g.sh |
| `unused-ami` | free | planted-now | compute, u1: AMI registered from a snapshot of a blank 1 GiB volume, never launched | e2e-moto.sh |
| `idle-dedicated-host` | free | blocked-by-free-plan | the Free plan denies ec2:AllocateHosts (a host also costs dollars an hour) | e2e-bundle.sh, e2e-moto.sh |
| `disabled-kms-key` | free | planted-now | data, u1: KMS key, then disabled; cleanup schedules deletion (7 days minimum; a key pending deletion is not billed) | e2e-moto.sh |
| `unused-private-ca` | free | blocked-by-free-plan | AWS Private CA is not in the Free plan; it also needs 30 days and costs $400 a month | e2e-moto.sh |
| `rds-orphan-snapshot` | free | planted-now | rds, u1: manual snapshot of a db.t4g.micro that is deleted before the scans | e2e-moto.sh |
| `empty-eks-cluster` | free | planted-now | eks, u1: EKS cluster on the default version with the STANDARD upgrade policy ($0.10 an hour, never the extended-support price), no nodes, in its own VPC with nothing running | e2e-moto.sh, e2e-pro29u.sh, e2e-pro30e.sh |
| `nat-no-routes` | free | planted-now | core, u0: the core NAT gateway, which no route table points at (idle-nat may report it instead; either passes) | e2e-bundle.sh, e2e-moto.sh |
| `idle-classic-lb` | free | planted-now | network, u1: internal Classic Load Balancer with no instances | e2e-moto.sh |
| `rds-old-class` | free | other | eu-north-1 offers no previous-generation DB class (db.t2, m3, m4, r4 are not orderable there); costhound's moto e2e covers it | e2e-moto.sh, e2e-pro30b.sh |
| `s3-versions-no-expiry` | free | planted-now | data, u1: versioned bucket with no rule that expires old versions | e2e-moto.sh |
| `r53-unused-health-check` | free | planted-now | network, u1: Route 53 CALCULATED health check with no children, used by no record (calculated checks bill like AWS-endpoint checks: the first 50 are free) | e2e-moto.sh |
| `empty-hosted-zone` | free | planted-now | network, u1: public hosted zone costhound-smoke-<id>.com with only its NS and SOA records (a zone deleted within 12 hours is not billed) | e2e-moto.sh |
| `orphan-alarm` | free | planted-aged | 30 days: an alarm in INSUFFICIENT_DATA on a metric nothing publishes ($0 within the 10 free alarms) | e2e-moto.sh, e2e-pro29p.sh |
| `idle-dms-instance` | free | blocked-by-free-plan | DMS is not in the Free plan; it also needs 7 days | e2e-moto.sh |
| `unused-workspace` | free | blocked-by-free-plan | WorkSpaces is not in the Free plan (and not offered in eu-north-1); it also needs 30 days | e2e-pro29r.sh |
| `unused-capacity-reservation` | free | blocked-by-free-plan | the Free plan denies ec2:CreateCapacityReservation; it also needs a day | e2e-moto.sh, e2e-pro30a.sh |
| `ec2-detailed-monitoring` | free | planted-now | compute, u1: the running t3.micro, with detailed monitoring turned on | e2e-moto.sh |
| `rds-graviton` | free | planted-now | rds, u1: PostgreSQL 14 (the region's default 14 minor) on db.t3.micro (x86) | e2e-moto.sh, e2e-pro30b.sh |
| `api-cache-unused` | free | planted-now | data, u1: REST API stage with a 0.5 GB cache ($0.02 an hour) and caching turned off for every method (`*/*`) | e2e-moto.sh, e2e-pro29s.sh |
| `cloudtrail-duplicate` | free | planted-now | data, u1: two single-Region trails logging the same management events to one bucket (the second is flagged) | e2e-moto.sh |
| `idle-nat` | pro | planted-now | network, u0: private NAT gateway in the network VPC that a route table points at. Soft: needs its first BytesOutToDestination datapoint | e2e-bundle.sh, e2e-moto.sh, e2e-pro29.sh |
| `nat-cross-az` | pro | planted-aged | 2 days: two NAT gateways in two AZs, a route table sending one AZ's subnet to the other AZ's NAT, an instance there, and about 8 GB a day through that NAT (about $5) | e2e-moto.sh |
| `nlb-cross-zone` | pro | planted-aged | 2 days: NLB in two AZs with cross-zone on, a healthy target in each AZ, and 12-16 GB a day through it | e2e-moto.sh, e2e-pro29b.sh |
| `tgw-vpc-peering` | pro | blocked-by-free-plan | the Free plan denies Transit Gateway | e2e-moto.sh, e2e-pro29b.sh |
| `endpoint-extra-zones` | pro | planted-now | network, u0: STS interface endpoint with private DNS in three AZs, in a VPC whose only in-use network interfaces are in one AZ, where an instance calls STS every 5 seconds: the two extra zones are about $15 a month. Soft: needs the endpoint's first BytesProcessed datapoint | e2e-moto.sh, e2e-pro29b.sh |
| `nat-share-nonprod` | pro | planted-aged | 2 days: two NAT gateways tagged env=dev in two AZs, each routed from its own AZ and moving over 1 GiB a day | e2e-moto.sh, e2e-pro29.sh |
| `data-transfer-spend` | pro | covered-only-by-moto-e2e | needs $25 of billed data transfer of one kind in 30 days (about 280 GB out to the internet); not worth buying for a smoke test | e2e-pro29u.sh |
| `cost-anomalies` | pro | other | account state, not a plant, and read through Cost Explorer's anomaly API ($0.01 a request), which the smoke test turns off with -no-cost-explorer. It fires as no-anomaly-monitors on an account with no monitor; real anomalies need billing history | e2e-moto.sh |
| `quiet-load-balancer` | pro | planted-aged | 1 day: ALB with a listener and one registered target, no requests | e2e-bundle.sh |
| `eks-extended-support` | pro | too-expensive | a cluster on a version in extended support costs $0.60 an hour in eu-north-1 ($0.10 + $0.50 extended support) | e2e-pro29u.sh, e2e-pro29y.sh |
| `rds-extended-support` | pro | planted-now | rds, u1: PostgreSQL 14, default minor (standard support ends 2027-02-28): fires as the 180-day forecast, with no surcharge yet | e2e-moto.sh, e2e-pro29i.sh |
| `elasticache-extended-support` | pro | planted-now | data, u1: Redis 6.2 on cache.t4g.micro (standard support ends 2027-02-01): fires as the 180-day forecast, with no surcharge yet | e2e-pro29h.sh |
| `idle-dynamodb` | pro | planted-now | data, u0: a separate provisioned table, 1 read and 1 write unit, never read or written. Soft: needs its first ConsumedCapacity datapoint | e2e-bundle.sh, e2e-pro29q.sh, e2e-pro30e.sh |
| `dynamodb-stale-ondemand` | pro | planted-aged | 91 days: on-demand table with no reads or writes | e2e-pro29e.sh, e2e-pro29q.sh |
| `dynamodb-ondemand-steady` | pro | planted-aged | 91 days: on-demand table with steady traffic worth $5 a month more than provisioned | e2e-pro29e.sh |
| `idle-dynamodb-index` | pro | planted-aged | 90 days: a GSI written in the first week, never read, costing $1 a month or more | e2e-pro29l.sh |
| `dynamodb-table-class` | pro | planted-now | data, u0: provisioned table created as Standard-IA at 45 write units, read and written: Standard capacity is 20% cheaper, about $5.80 a month (floors $5 and 15%). Soft: needs its first ConsumedCapacity datapoints, and AWS must not count the creation as a class change (the check waits 30 days after one; then it is planted-aged, 30 days) | e2e-pro29e.sh, e2e-pro29l.sh |
| `dynamodb-autoscaling-floor` | pro | planted-aged | 15 days: provisioned table with auto scaling whose minimum sits $10 a month above what it uses | e2e-pro29e.sh, e2e-pro29q.sh |
| `quiet-accelerator` | pro | blocked-by-free-plan | Global Accelerator is not in the Free plan | e2e-pro29w.sh, e2e-pro30a.sh |
| `lambda-errors` | pro | blocked-by-free-plan | the Free plan caps a function at 512 MB and a new account runs 5 calls at once: crossing the check's $5 floor at 512 MB takes about 20,000 s of failing calls, about 68 minutes, longer than the run waits (40). Where the account runs 20 or more calls at once, compute plants it: a 512 MB x86 function that sleeps 180 s and then fails, called 130 times asynchronously with retries off; the run waits for 112 errors (about $5.10 a month projected; about $0.20 once, inside the Lambda free tier). Otherwise it is reported SKIPPED with the account's concurrency | e2e-pro29j.sh |
| `lambda-timeouts` | pro | planted-now | compute, u1: 128 MB function with a 1 s timeout that sleeps 3 s, called 110 times; the run waits for 100 calls in CloudWatch (the check needs 100 or more, p90 duration at the timeout) | e2e-pro29j.sh |
| `idle-provisioned-concurrency` | pro | planted-aged | 1 day: provisioned concurrency of 1 on a 128 MB published version that nobody calls (about $0.05 a day, `TODO-PRICE`) | e2e-moto.sh, e2e-pro29j.sh |
| `aurora-serverless-pause` | pro | planted-aged | 14 days: Aurora Serverless v2 with a 0.5 ACU minimum, idle | e2e-moto.sh, e2e-pro30b.sh, e2e-pro30e.sh |
| `idle-ecs-service` | pro | planted-aged | 16 days: Fargate service behind an ALB target group with no requests | e2e-bundle.sh, e2e-moto.sh, e2e-pro30e.sh |
| `ecs-cluster-overprovisioned` | pro | planted-aged | 15 days: three EC2 container instances of one type with little reserved | e2e-pro29l.sh |
| `fargate-oversized` | pro | planted-aged | 1 day after the service's deployment: 512 CPU / 1024 MB task that idles | e2e-pro29l.sh |
| `fargate-x86` | pro | planted-now | compute, u1: Fargate service, 256 CPU / 512 MB, x86, one task with a public IP in the default VPC, no load balancer. The run makes the ECS service-linked role when the account has none (free, kept) and retries the service while the new role can't be assumed yet | e2e-pro29l.sh |
| `elasticache-oversized` | pro | planted-aged | 31 days: a non-burstable node (cache.t* is left out by design) with real traffic | e2e-pro29h.sh |
| `elasticache-redis-to-valkey` | pro | planted-now | data, u1: the Redis 6.2 node (in u0 idle-elasticache may take it) | e2e-pro29h.sh |
| `rds-oversized` | pro | planted-aged | 2 days (across a UTC midnight): a non-burstable class such as db.m5.xlarge with one client connection a day | e2e-pro29d.sh, e2e-pro30b.sh |
| `rds-piops-to-gp3` | pro | planted-aged | 2 days (across a UTC midnight): an io1 database at the io1 minimum of 100 GiB and 1000 IOPS | e2e-pro29d.sh, e2e-pro30b.sh |
| `custom-metrics` | pro | planted-now | data, u1: 120 custom metrics put once in one namespace (the check needs 100 or more); billed for the hour they were put, about $0.05; CloudWatch has no delete, they expire | e2e-moto.sh, e2e-pro29q.sh, e2e-pro29v.sh |
| `s3-cold-standard-bucket` | pro | planted-aged | 32 days: 1 TiB in S3 Standard with a request-metrics filter and no GETs | e2e-moto.sh, e2e-pro29.sh, e2e-pro29c.sh |
| `s3-standard-no-tiering` | pro | planted-aged | 1-2 days: 1 TiB in S3 Standard (the first daily size datapoint) | e2e-moto.sh |
| `idle-efs` | pro | planted-now | data, u0: EFS with one mount target and no client, provisioned at 1 MiB/s. Soft: needs a complete ClientConnections series | e2e-pro29g.sh |
| `efs-provisioned-throughput` | pro | planted-aged | 2 days: provisioned at 2 MiB/s or more with a mounted client doing daily reads, writes and metadata calls | e2e-pro29g.sh |
| `idle-kinesis` | pro | blocked-by-free-plan | Kinesis Data Streams is not in the Free plan | e2e-bundle.sh |
| `opensearch-extended-support` | pro | planted-now | search, u1: OpenSearch 2.3 domain on one t3.small.search with a 10 GiB gp2 volume ($0.041 an hour plus the same again for extended support) | e2e-moto.sh |
| `idle-opensearch` | pro | planted-now | search, u0: the same domain, never queried. Soft: needs its first request and node datapoints | e2e-pro29o.sh |
| `idle-transfer-server` | pro | blocked-by-free-plan | Transfer Family is not in the Free plan | e2e-moto.sh, e2e-pro29n.sh |
| `idle-resolver-endpoint` | pro | planted-aged | 31 days: a Resolver endpoint with two IPs and no queries (about $0.25 an hour) | e2e-moto.sh, e2e-pro29k.sh |
| `idle-dx-connection` | pro | blocked-by-free-plan | Direct Connect is not in the Free plan, and it needs a physical port held 14 days | e2e-pro29s.sh |
| `lightsail-waste` | pro | planted-now | data, u1: Lightsail static IP attached to nothing and an 8 GB disk attached to nothing | e2e-pro29w.sh |
| `idle-appstream-fleet` | pro | blocked-by-free-plan | AppStream 2.0 is not in the Free plan (and not offered in eu-north-1) | e2e-pro29v.sh |
| `idle-osi-pipeline` | pro | planted-aged | 2 days: OpenSearch Ingestion pipeline with one OCU and no data (about $0.24 an hour) | e2e-pro29s.sh |
| `idle-mq` | pro | planted-aged | 15 days: mq.t3.micro broker with no connections | e2e-pro29m.sh |
| `idle-apprunner-service` | pro | blocked-by-free-plan | App Runner is not in the Free plan (and not offered in eu-north-1) | e2e-pro29v.sh |
| `idle-docdb-elastic` | pro | blocked-by-free-plan | DocumentDB Elastic is not in the Free plan (and not offered in eu-north-1) | e2e-pro29v.sh |
| `unused-shield-advanced` | pro | cannot-plant-purchase | Shield Advanced is a one-year subscription at $3,000 a month | e2e-pro29t.sh |
| `cloudfront-dedicated-ip-ssl` | pro | too-expensive | dedicated-IP custom SSL is $600 a month (about $0.82 an hour) and needs a domain and its certificate | e2e-pro29t.sh |
| `idle-fsx` | pro | blocked-by-free-plan | FSx is not in the Free plan; it also needs 31 days | e2e-moto.sh, e2e-pro29p.sh |
| `idle-opensearch-serverless` | pro | planted-aged | 1 day: an empty collection group with minimum OCUs above zero | e2e-moto.sh |
| `idle-sagemaker-endpoint` | pro | other | needs a model with a serving container that answers /ping before the endpoint reaches InService; the smoke test does not build one | e2e-bundle.sh |
| `idle-bedrock-provisioned-throughput` | pro | cannot-plant-purchase | Provisioned Throughput is bought in model units (tens of dollars an hour, terms of months) and needs 15 days | e2e-moto.sh |
| `stale-synthetics-canary` | pro | planted-aged | 31 days: a canary that fails every run | e2e-moto.sh |
| `idle-sagemaker-notebook` | pro | planted-aged | 30 days: ml.t3.medium notebook in service and never modified | e2e-moto.sh |
| `idle-kendra-index` | pro | blocked-by-free-plan | Kendra is not in the Free plan (and not offered in eu-north-1) | e2e-moto.sh |
| `comprehend-idle-endpoint` | pro | blocked-by-free-plan | Comprehend is not in the Free plan (and not offered in eu-north-1) | e2e-pro29r.sh |
| `idle-glue-session` | pro | too-expensive | a session has at least 2 workers: 2 DPU at $0.277-0.44 per DPU-hour in eu-north-1 is $0.55-0.88 an hour, and it must be 30 minutes old | e2e-pro29r.sh |
| `opensearch-oversized` | pro | planted-aged | 2 days: an xlarge data node with low CPU and heap and one request a day (about $0.30 an hour) | e2e-pro29o.sh |
| `idle-emr-serverless-app` | pro | blocked-by-free-plan | EMR Serverless is not in the Free plan | e2e-moto.sh, e2e-pro30e.sh |
| `idle-neptune-graph` | pro | blocked-by-free-plan | Neptune Analytics is not in the Free plan | e2e-moto.sh |
| `keyspaces-provisioned-unused` | pro | blocked-by-free-plan | Keyspaces is not in the Free plan | e2e-moto.sh |
| `redshift-oversized` | pro | blocked-by-free-plan | Redshift is not in the Free plan | e2e-moto.sh, e2e-pro29o.sh, e2e-pro30c.sh |
| `idle-redshift` | pro | blocked-by-free-plan | Redshift is not in the Free plan | e2e-bundle.sh, e2e-pro29m.sh, e2e-pro29o.sh, e2e-pro30c.sh |
| `idle-tgw-attachment` | pro | blocked-by-free-plan | the Free plan denies Transit Gateway | e2e-pro29k.sh |
| `idle-elasticache` | pro | planted-now | data, u0: the Redis 6.2 cache.t4g.micro node, nothing connected ($0.02 an hour). Soft: needs its first CPU and command datapoints | e2e-pro29h.sh |
| `idle-msk` | pro | blocked-by-free-plan | MSK is not in the Free plan | e2e-pro29m.sh |
| `idle-client-vpn` | pro | blocked-by-free-plan | the Free plan denies Client VPN | e2e-pro29w.sh |
| `vpn-tunnels-down` | pro | blocked-by-free-plan | the Free plan denies Site-to-Site VPN | e2e-moto.sh, e2e-pro29k.sh |
| `idle-rds` | pro | planted-now | rds, u0: the Multi-AZ db.t4g.micro, nothing connected (where the account allows a replica, the PostgreSQL 14 database has one, so idle-rds leaves it out). Soft: needs its first DatabaseConnections datapoints | e2e-pro29d.sh, e2e-pro29i.sh, e2e-pro29n.sh, e2e-pro30b.sh |
| `idle-rds-replica` | pro | blocked-by-free-plan | a Free plan account runs two DB instances at once and the replica would be a third (the PostgreSQL one stays; the snapshot's source, then the Multi-AZ one, take the other slot). rds still tries a read replica of the PostgreSQL 14 database and expects it at u0 (soft) where a third instance is allowed; on the Free plan it is reported SKIPPED | e2e-pro29i.sh |
| `idle-db-cluster` | pro | planted-aged | 1 day: Aurora cluster with one db.t4g.medium writer and no connections | e2e-pro29i.sh, e2e-pro30b.sh |
| `aurora-storage-config` | pro | planted-aged | 2 days: Aurora cluster with a connection and enough I/O or instance cost for a $20 a month change | e2e-pro29d.sh, e2e-pro30b.sh |
| `quiet-classic-lb` | pro | planted-now | network, u0: internal Classic Load Balancer with one healthy instance and no requests. Soft: needs its first HealthyHostCount datapoint | e2e-pro29k.sh |
| `idle-network-firewall` | pro | blocked-by-free-plan | Network Firewall is not in the Free plan; it also needs 14 days ($0.40 an hour) | e2e-moto.sh |
| `ec2-sqlserver-overprovisioned` | pro | blocked-by-free-plan | needs a 12xlarge or bigger Windows + SQL Server instance; the Free plan launches only Free Tier types | e2e-moto.sh, e2e-pro29t.sh |
| `idle-ec2` | pro | planted-now | compute, u0: the running t3.micro. Soft: its boot can push CPU past the 10% peak idle-ec2 allows for the day | e2e-pro29f.sh, e2e-pro29n.sh, e2e-pro29t.sh, e2e-pro29x.sh, e2e-pro29y.sh, e2e-pro29z.sh, e2e-pro30c.sh |
| `idle-emr` | pro | blocked-by-free-plan | EMR is not in the Free plan | e2e-pro29o.sh, e2e-pro29t.sh, e2e-pro30e.sh |
| `emr-no-auto-termination` | pro | blocked-by-free-plan | EMR is not in the Free plan | e2e-moto.sh, e2e-pro29o.sh, e2e-pro29t.sh |
| `emr-prev-gen-instances` | pro | blocked-by-free-plan | EMR is not in the Free plan, and previous-generation types are not Free Tier types | e2e-pro29t.sh |
| `spot-candidate-nonprod` | pro | planted-now | compute, u1: Auto Scaling group of one t3.micro tagged env=dev | e2e-pro29.sh, e2e-pro29y.sh, e2e-pro30c.sh |
| `spot-candidate-prod-lb` | pro | other | The smoke test group is tagged dev and has no load balancer. Unit tests cover the On-Demand floor and Spot pricing. | spot_prod_lb_pro_test.go, spot_pro_test.go |
| `quiet-api-cache` | pro | planted-aged | 1 day after the stage's last update: a 0.5 GB stage cache with caching on and no hits or misses | e2e-pro29s.sh |
| `idle-attached-ebs` | pro | planted-now | compute, u0: raw 1 GiB gp3 and 4 GiB io1 data disks on the running t3.micro. Soft: needs the volumes' first datapoints | e2e-pro29f.sh, e2e-pro29q.sh, e2e-pro29t.sh |
| `ebs-provisioned-performance` | pro | planted-aged | 15 days: gp3 or io1/io2 data disk with IOPS above what it uses | e2e-pro29f.sh, e2e-pro29q.sh |
| `eks-overrequested` | pro | planted-aged | 1 day: EKS cluster with Free Tier nodes and Container Insights, pods requesting far more than they use | e2e-moto.sh, e2e-pro29y.sh |
| `eks-nodegroup-underused` | pro | planted-aged | 1 day: managed node group of 2+ m7i-flex.large (Free Tier) with Container Insights and $20 a month to save | e2e-pro29.sh, e2e-pro29y.sh |
| `idle-memorydb` | pro | blocked-by-free-plan | MemoryDB is not in the Free plan | e2e-pro29o.sh |
| `idle-rds-proxy` | pro | planted-aged | 2 days: RDS Proxy in front of a db.t4g.micro with no client connections | e2e-pro29n.sh |
| `idle-dax` | pro | blocked-by-free-plan | DAX is not in the Free plan | e2e-pro29m.sh |
| `idle-cloudhsm` | pro | blocked-by-free-plan | CloudHSM is not in the Free plan (about $1.50 an hour) | e2e-pro29s.sh |
| `idle-mwaa` | pro | blocked-by-free-plan | MWAA is not in the Free plan | e2e-pro29v.sh |
| `redshift-orphan-snapshot` | pro | blocked-by-free-plan | Redshift is not in the Free plan; it also needs 30 days | e2e-pro29m.sh, e2e-pro30c.sh |
| `waf-unused-web-acl` | pro | planted-now | network, u1: regional web ACL with no rules, attached to nothing ($5 a month prorated) | e2e-moto.sh, e2e-pro29n.sh |
| `rds-multiaz-nonprod` | pro | planted-now | rds, u1: Multi-AZ db.t4g.micro tagged env=dev. A Free plan account runs two DB instances at once, so there it is made once the snapshot's source is deleted | e2e-pro29d.sh, e2e-pro30b.sh |
| `burstable-surplus-credits` | pro | planted-aged | 8 days: t3.small in unlimited mode burning CPU above baseline every day | e2e-moto.sh, e2e-pro29f.sh |
| `workspace-billing-mode` | pro | blocked-by-free-plan | WorkSpaces is not in the Free plan; it also needs 14 days of use and -usage-days 14 | e2e-pro29r.sh |
| `log-ingest` | pro | planted-now | data, u1: log group with a few events (the check needs -usage-days 1 or more) | e2e-pro29u.sh |
| `flow-logs-duplicate` | pro | planted-now | network, u1: a VPC flow log and a subnet flow log in that VPC, to two log groups | e2e-pro29b.sh |
| `public-ipv4-in-use` | pro | planted-now | compute, u1: the running t3.micro's auto-assigned public IPv4 | e2e-moto.sh, e2e-pro29n.sh |
| `idle-endpoint` | pro | planted-now | network, u0: KMS interface endpoint in one subnet that nothing calls. Soft: CloudWatch must answer for the endpoint's BytesProcessed (a new endpoint may have no series yet) | e2e-bundle.sh |
| `cost-hub` | pro | other | account state, not a plant: an account not enrolled in Cost Optimization Hub gets 'Cost Optimization Hub is off'; the run reports it when seen (soft). Recommendations need enrollment and AWS's own analysis | e2e-pro29x.sh, e2e-pro29z.sh |
| `compute-optimizer` | pro | covered-only-by-moto-e2e | needs enrollment and about 14 days of AWS analysis before AWS recommends anything | e2e-moto.sh, e2e-pro29x.sh, e2e-pro29z.sh |
| `commitment-underused` | pro | cannot-plant-purchase | needs a bought Reserved Instance or Savings Plan (the Free plan also denies buying them) | e2e-moto.sh, e2e-pro29x.sh, e2e-pro29z.sh |
| `commitments` | team | covered-only-by-moto-e2e | purchase recommendations come from Cost Optimization Hub after weeks of usage history | e2e-moto.sh, e2e-pro29x.sh, e2e-pro29z.sh |
| `commitments-expiring` | team | cannot-plant-purchase | needs a Reserved Instance or Savings Plan ending within 30 days | e2e-moto.sh |
| `off-hours` | team | planted-aged | 14-28 days: a non-prod resource idle the same hours every week and busy the rest | e2e-moto.sh, e2e-pro29.sh, e2e-pro29d.sh, e2e-pro29o.sh, e2e-pro29x.sh, e2e-pro29z.sh, e2e-pro30b.sh, e2e-pro30c.sh, e2e-pro30d.sh |
