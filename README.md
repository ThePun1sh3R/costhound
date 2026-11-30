# costhound

costhound runs read-only on your machine, finds AWS resources you pay for and don't use, and estimates the waste in dollars. Pro adds Azure and Google Cloud.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/banner-dark.svg">
    <img src="docs/assets/banner-light.svg" width="880" alt="costhound cloud cost report">
  </picture>
</p>

## Install

- **Linux or macOS** (also AWS CloudShell). Run `curl -fsSL https://raw.githubusercontent.com/ThePun1sh3R/costhound/main/install.sh | sh`.
- **Windows**. Download the `.exe` from [Releases](https://github.com/ThePun1sh3R/costhound/releases).
- **Go**. Run `go install github.com/ThePun1sh3R/costhound@latest` for the free build.

The installer checks the SHA-256 sum before installing. If `costhound` isn't found, add `~/.local/bin` to your PATH ([details](docs/install.md)).

## First scan

1. **Log in to AWS** as you normally do. Use `aws login`, `aws sso login`, or an AWS profile you've already set up. [AWS permissions](docs/permissions.md).
2. **Run a scan** from your terminal.

   ```sh
   costhound
   ```

   If you use a named profile, run `costhound -profile <name>` with your profile name.

Example output (excerpt)

```text
Estimated waste: $8.00 / month  (about $96.00 / year)

Findings, biggest first:
### Free

<details>
<summary><b>Show the 43 Free checks</b></summary>

| Check | What it finds | Priced |
|---|---|---|
| Unattached EBS volumes | Disks attached to nothing, billed in full | yes |
| Stopped instances still paying for disks | Instances stopped for 7+ days whose disks are still billed | yes |
| Public IPs doing nothing | Elastic IPs attached to nothing or to a stopped instance ($3.65/mo each) | yes |
| Old snapshots nobody uses | Snapshots older than 90 days that none of your AMIs use and that AWS Backup or Data Lifecycle Manager didn't make, grouped by source volume | yes, when the whole group can go |
| gp2 volumes that should be gp3 | gp3 matches their speed for up to 20% less, online, no downtime | yes |
| io1/io2 volumes that fit gp3 | Provisioned-IOPS disks whose IOPS gp3 can deliver for much less (up to 80,000 IOPS, 16,000 on Outposts; Multi-Attach disks can only change between io1 and io2) | yes |
| Multi-Attach io1 volumes that cost less as io2 | Shared io1 disks above 32,000 IOPS, which gp3 can't take: io2 costs the same per GiB and less per IOPS, changed online | yes |
| Log groups that never expire | CloudWatch log groups set to "never expire" | yes (storage) |
| Load balancers with no targets | ALB/NLB/GWLB with no registered targets; an ALB with a listener that redirects or returns a fixed response is low (it still answers users) | yes |
| VPCs with a NAT gateway and no S3 gateway endpoint | Private subnets in a VPC that has NAT but no free S3 gateway endpoint | flagged |
| Paid S3/DynamoDB endpoints where a free one works | Interface endpoints ($7.30/mo per AZ) in VPCs with no free gateway endpoint | yes |
| Old-generation instance types | Previous-generation EC2 families t1, t2, m1 to m4, c1, c3, c4, r3, r4, i2, d2, g2, g3, p2, x1 and x1e: what the usual pick and the cheapest current type at least as big cost an hour for plain Linux On-Demand in the instance's zone; EMR nodes are left out | flagged |
| EC2 instances that could run on Graviton | Running Linux x86 instances (c, m and r families, 5th to 8th generation, and t3/t3a) whose Graviton type of the same size is offered in their zone, per instance or per Auto Scaling group; everything on them needs an arm64 build | yes, at On-Demand prices (low confidence) |
| Global Accelerators that route nothing | Standard accelerators that are disabled, or have no listener or no endpoint: $18.25/mo each until deleted, enabled or not (custom routing accelerators aren't read) | yes |
| Secrets nobody reads | Secrets Manager secrets not read in 90 days ($0.40/mo each) | yes |
| Container images piling up in ECR | Untagged images and repositories with no lifecycle policy | yes (storage) |
| Lambda functions on x86 instead of arm64 | arm64 is about 20% cheaper per GB-second | flagged |
| Buckets that keep failed uploads forever | Buckets with no rule to abort incomplete multipart uploads | flagged |
| ElastiCache on old node types | Clusters on t2, m4, r4 and older node types; Graviton nodes are faster for about the same price or less | flagged |
| DynamoDB tables paying for their peak all day | Provisioned tables with no auto scaling (on-demand bills only what's used) | flagged, with the table's cost |
| Snapshots with Fast Snapshot Restore left on | Fast Snapshot Restore bills $0.75/hour per snapshot per AZ ($547.50/mo) whether you restore or not | yes |
| Backups of resources that no longer exist | AWS Backup recovery points of deleted disks and instances, with their size and cost | flagged, with the cost |
| EFS file systems nothing can reach | File systems with no mount targets, billed for every GB | yes |
| AMIs nobody launches | Your AMIs older than 90 days that no instance or launch template uses; their snapshots are billed until you deregister them and delete the snapshots | yes, when nothing else shares their snapshots |
| Dedicated Hosts running no instances | Allocated hosts with nothing on them, billed by the hour anyway (an m5 host is $3,700/mo) | yes |
| KMS keys switched off but still billed | Disabled customer managed keys (and keys with no key material) still cost $1/mo per key version; keys waiting for deletion are free | yes |
| Private CAs billed while they can't issue | AWS Private CAs at least 30 days old that never got a CA certificate, expired, or are disabled: $400/mo each ($50 in short-lived mode) until deleted. A disabled CA is low, except in short-lived mode after 7 days disabled (high) and a subordinate disabled for 395 days that no ACM certificate names (medium); CAs shared with other accounts or trusted by IAM Roles Anywhere are low too | yes |
| RDS snapshots of deleted databases | Manual DB and cluster snapshots older than 90 days whose database is gone ($0.095/GB-mo, Aurora $0.021) | yes, unless live databases' free backup allowance may cover them |
| EKS clusters with nothing to run on | Clusters with no node groups, Fargate profiles, Auto Scaling groups or EKS Capabilities, and no instance in their VPC: the control plane still bills $73/mo (more on a larger control-plane tier) | yes |
| NAT gateways no route uses | NAT gateways that no route table points at: nothing can use them, and each bills $32.85/mo | yes |
| Classic Load Balancers with no instance in service | Classic Load Balancers with no registered instance, or none in service, $18.25/mo each | yes |
| RDS databases on previous-generation classes | db.m1-m4, db.r3/r4 and db.t1/t2 databases, priced against the current class of the same size (Graviton when the engine version runs on it) | yes, for MySQL, MariaDB and PostgreSQL |
| Versioned buckets that keep every old version | Buckets with versioning on (or suspended) and no rule that expires old versions; MFA Delete and Object Lock buckets are marked low | no: their size needs S3 Inventory |
| Route 53 health checks nothing uses | Health checks no record set, calculated health check or AWS service uses (run once per scan, whatever the regions) | at least their optional features: the first 50 on AWS endpoints are free |
| Route 53 hosted zones with no records | Public hosted zones with only their NS and SOA records, $0.50/mo each for an account's first 25 zones and $0.10 after; private zones, zones another AWS service made, and DNSSEC-signed ones are left out | yes |
| CloudWatch alarms on resources that are gone | Single-metric alarms with no data for 30 days whose instance, volume, NAT gateway, load balancer, DB instance, function, table, stream, cache cluster, Auto Scaling group or log group no longer exists; metric math, composites and the alarms they name, and Auto Scaling's own alarms are left out | yes, $0.10/mo each ($0.30 high resolution) after the account's 10 free alarms |
| Idle DMS replication instances and Serverless replications | Instances at least 7 days old with no tasks, or only tasks stopped or failed for 7 days or more (from each task's stop time), and Serverless replications stopped or failed for 7 days. Free prices instances at the us-east-1 rate (most regions charge more); Pro also needs CPU to peak at 5% or less over the usage window, uses the region's price, and leaves unpriced an instance a Database Savings Plan may cover. A Single-AZ dms.t3.micro (it may be free tier) and Serverless replications aren't priced | yes, for instances with a known price |
| WorkSpaces nobody signed in to for 30 days | AlwaysOn and AutoStop WorkSpaces with no sign-in for 30 days by WorkSpaces' own record (Pro also catches ones nobody ever signed in to, from CloudWatch): their monthly fee (the free version prices Windows license-included seats on the bundles' default volume sizes at the US East rate; other seats are listed, not priced), saved from the month after a terminate; BYOL WorkSpaces aren't priced when fewer than 50 would be left in the region, and a directory's last WorkSpaces are called out | yes |
| EC2 Capacity Reservations nobody uses | On-Demand Capacity Reservations holding capacity no instance uses (Pro: never used once over the usage window), billed at the On-Demand rate either way; only those this account pays for, priced above any commitment and to their end date | yes |
| EC2 detailed monitoring nobody needs | Running instances with detailed monitoring on: about 7 one-minute metrics each, billed as custom metrics (priced at $0.10 a metric, about $0.70 an instance-month: AWS's rate past 10,000 metrics in the bill; up to $2.10 below that, less past 250,000); an Auto Scaling group is one finding, fixed in its launch template | yes |
| RDS databases that could run on Graviton | MySQL, MariaDB and PostgreSQL databases on db.m5/m6i/m7i, r5/r6i/r7i or t3 whose version runs on the Graviton class of the same size | yes |
| API Gateway caches no method uses | REST API stages billed for a cache ($14.60 to $2,774/mo by size) while caching is off for every method and the stage default | yes |
| CloudTrail trails delivering a second copy of management events | A trail that copies the management events another trail (often the organization trail) already delivers in a region: AWS bills every copy after the first, $2.00 per 100,000 events | no: costhound can't count the events |

</details>

### Pro

<details>
<summary><b>Show the 103 Pro checks</b></summary>

| Check | What it finds |
|---|---|
| EC2 instances overprovisioned for SQL Server | Running license-included SQL Server Standard or Web instances above the edition's 48 or 32 vCPU limit. Estimates savings at regional On-Demand rates for a smaller type in the same family with the same license and tenancy. |
| NAT gateways with (almost) no traffic | NAT gateways that sent less than 1 GB in 14 days, still billed $32.85/mo |
| NAT gateways that subnets in other zones route through | Every byte from those subnets also pays cross-zone transfer, $0.01/GB each way. Reported when a NAT gateway per zone, or pointing the subnets at one that is already there, costs less than that transfer |
| Network Load Balancers sending traffic across zones | Cross-zone load balancing is on although every zone has healthy targets of its own, so most of the traffic also pays cross-zone transfer, $0.01/GB each way. Turning it off keeps each zone's traffic in that zone |
| Transit Gateways that only join two VPCs | A Transit Gateway that connects just two VPCs pays an hourly fee for each attachment and a fee per GB. A VPC peering connection between the two has no hourly fee and is free within a zone |
| Interface endpoints in zones nothing in the VPC runs in | An interface endpoint bills every hour for each zone it has a network interface in. Zones where nothing in the VPC runs can go, keeping at least two for availability |
| Non-production NAT gateways cheaper to share with another zone | A zone's own NAT gateway bills hours and an IPv4 address every month. When a dev or test one moves so little that cross-zone transfer costs less, its subnets can use the VPC's busiest NAT |
| Data-transfer charges by kind and region, from your bill | Where the data-transfer dollars of the last 30 days went, from Cost Explorer: inter-AZ, NAT gateway processing, internet and CloudFront egress, other regions, Transit Gateway and interface endpoint processing, per region from $25. Each names its top services, the busiest NAT gateways where CloudWatch already measured them, how much the findings above already price of it, and the steps for the rest. Billed cost to review, not added to the waste total (one Cost Explorer request, about $0.01; skipped with `-no-cost-explorer`) |
| Load balancers with targets but no traffic | ALB/NLB with targets and no requests, redirects, connections or bytes in 14 days |
| Interface and Gateway Load Balancer endpoints with no traffic | Endpoints that processed nothing: interface endpoints are billed $7.30/mo per AZ, Gateway Load Balancer endpoints $7.30/mo each (their fix lists the routes that target them, as comments) |
| Log groups that ingest the most | Standard-class log groups that ingest 10 GB or more a month, and what the Essentials class (formerly Infrequent Access) saves on ingestion, or S3 for VPC flow logs |
| VPC flow logs delivering the same traffic to CloudWatch Logs twice | A broader flow log on the same VPC, subnet or interface already captures the traffic; priced from measured ingest when the log group holds one flow log |
| Public IPv4 on resources that may not need it | Auto-assigned public IPs on EC2 and public databases, $3.65/mo each |
| EKS clusters paying for extended support | Clusters on a Kubernetes version past standard support: 6x the control-plane price |
| RDS and Aurora on engine versions past standard support | Databases billed per vCPU-hour for extended support, plus the ones about to start (the dates are read from AWS, not built in) |
| ElastiCache Redis OSS paying for extended support | Redis OSS 4/5 caches billed extra since 2026-02-01 (v6 from 2027-02-01), priced per node from AWS's Price List |
| DynamoDB tables with provisioned capacity and no traffic | Provisioned tables (and their indexes) with zero reads and writes in 14 days |
| On-demand DynamoDB tables unused for 90 days | Active tables with zero consumed read and write units in 90 full UTC days and today so far, including global secondary indexes. Estimates table storage at regional Standard or Standard-IA list rates before the free tier and backup charges. |
| On-demand DynamoDB tables whose steady traffic costs less on provisioned capacity | On-demand tables with steady traffic in 14 days of hourly CloudWatch consumed units, modelled against provisioned capacity sized to each day's peak minute at 70% utilization; global tables and tables under the per-region metric cap are left out |
| DynamoDB indexes nobody reads | Global secondary indexes with no reads in 90 days (whatever `-usage-days` says, for monthly and quarterly jobs) while the table's writes are still copied into them: their storage and writes, or their own provisioned capacity; a global table's index only when it's idle in every replica |
| DynamoDB tables on the costlier table class | Tables that would cost at least $5/mo and 15% less on the other class (Standard or Standard-IA), modelled from the window's CloudWatch use and the region's prices, with the region's free tier counted; global tables are left out |
| DynamoDB auto scaling with a minimum far above use | Provisioned tables (or indexes) whose auto scaling minimum stayed above what 14 days of CloudWatch traffic needed at the target utilization, priced from capacity-unit hours with the region's free tier counted; idle tables are left to idle-dynamodb |
| Global Accelerators with no traffic | Enabled accelerators with endpoints and no new flow or byte over the window, while their endpoint health kept reporting. Not yet seen on a real idle accelerator: if AWS stops reporting endpoint health without traffic, this check stays silent rather than guess |
| Lambda functions whose calls keep failing | Functions with 10% or more failed calls (100+) over the window, still failing in the last 3 days, with what the failed calls cost at most (listed from $5/mo); not counted in the total (fixing the bug lowers the bill only when the failures were retries) |
| Lambda functions frequently reaching their timeout | Functions with at least 100 invocations and a p90 duration of at least 98% of the configured timeout. Estimates the compute cost if 10% of calls timed out. The estimate stays outside the savings total. |
| Lambda provisioned concurrency nobody uses | Versions and aliases kept warm for calls that don't come over the usage window (none, or fewer than allocated even with a quarter to spare; callers that bypass the alias), priced at the provisioned-concurrency rate; with Application Auto Scaling, its minimum |
| Non-production Auto Scaling group, EKS node group, Karpenter NodePool or EMR TASK nodes running only On-Demand | Running Linux instances with no configured Spot share or, for Karpenter NodePools, no running Spot or Capacity Reservation nodes; EMR CORE and MASTER nodes are ignored and only TASK nodes count; EMR clusters that end after their last step, or started less than a week ago, are skipped. Karpenter NodePools on EKS Auto Mode are skipped. Leaves findings unpriced when a Reserved Instance or an active Compute or EC2 Instance Savings Plan may cover the group |
| Aurora Serverless v2 clusters that could pause when idle | Clusters held at a minimum above 0 ACUs while their instances sit idle for hours: at 0 an instance pauses after 5 idle minutes and isn't billed for capacity, priced per idle stretch at the capacity measured then (the writer pauses only when the whole cluster is idle; binary logging, logical replication, global databases and provisioned instances keep it awake) |
| ECS services with running tasks and no load balancer traffic | Active services older than 15 days with zero traffic on every ALB or NLB target group on every full UTC day of the usage window (14 by default). Sparse metrics can produce low-confidence, unpriced findings when target group health still reports. Services without a reliable traffic signal stay unjudged. Linux Fargate On-Demand is priced at regional rates for the current task count. EC2, Fargate Spot and Windows findings are unpriced. |
| Fargate services sized bigger than their busiest task needs | Linux Fargate services whose busiest task's CPU and memory peaks over the window fit a cheaper valid task size (25% CPU and 33% memory to spare), priced for the tasks running now; auto-scaled services and ones deployed inside the window aren't judged; Fargate Spot services are flagged, not priced |
| Fargate services on x86 that could run on Graviton | Linux Fargate On-Demand services on x86_64 with running tasks, priced as the vCPU and memory rate gap to ARM64 for the tasks running now; GPU tasks, Windows, Fargate Spot-only and mixed capacity strategies are skipped; yields when idle-ecs-service or fargate-oversized already reported the service |
| ECS clusters with excess EC2 container instances (preview) | `ecs-cluster-overprovisioned` uses 14 full UTC days of hourly CPU and memory reservation peaks to estimate how many whole Linux EC2 instances a cluster of three or more can remove while staying at or below 80% reservation. The target count is at least two, at least the number of Availability Zones in use, and at least the desired replica count of each `distinctInstance` service. The check skips mixed types, draining or disconnected agents, Windows, external and accelerator instances, ECS Managed Instances, deliberate spare capacity, `memberOf` constraints, replica tasks reserving over half an instance's CPU or memory, and gaps in daily metrics. Regional Linux On-Demand rates price the estimate. Clusters with Spot instances or missing prices are reported unpriced. Fixes are review-only. |
| ElastiCache clusters a node size bigger than their peak load needs | Node-based Redis OSS, Valkey and Memcached caches (a replication group or a standalone cluster) whose busiest node's peaks over at least 30 full UTC days fit one node size down in the same family: peak used memory at most half the smaller node's advertised memory (Price List memory includes reserved-memory-percent, default 25%), engine CPU at or below 40% (Memcached scaled by current/target vCPUs; host CPU checked too when the target has 2 vCPUs), Evictions 0 every day, and no NetworkBandwidthIn/Out or NetworkPacketsPerSecondAllowanceExceeded over the window, with CPUUtilization reported on every day on every node. Priced from the Price List as the hourly difference of every node, On-Demand; reserved nodes are never counted as savings (a covered cache is flagged unpriced). Burstable, previous-generation and data-tiering types, caches mid-change, ones with only host CPU (no EngineCPUUtilization), and ones idle-elasticache owns aren't judged |
| ElastiCache Redis OSS caches that could run Valkey on the same nodes for less | Node-based Redis OSS replication groups and standalone clusters (every member available, one engine and node type, not idle-elasticache's): priced as nodes times the Redis minus Valkey On-Demand node rate from the Price List; an active reserved node of the same family is unpriced; when elasticache-oversized also recommends a smaller type, Valkey savings use that target type so the two findings add up |
| CloudWatch custom metrics: where the monitoring bill comes from | Namespaces with the most custom metrics (Container Insights, the CloudWatch agent, your apps) and what they cost |
| Large S3 Standard buckets with no object reads for 30 days | Buckets with at least 1 TiB in S3 Standard and no tiering whose own whole-bucket request metrics counted requests from the window's first two days and no object read (GET) in 30 days. Priced as the move to Intelligent-Tiering: everything beyond 128 KiB per object goes to Infrequent Access, minus the monitoring fee, at the region's list prices. Buckets without request metrics stay on the cost-only check below. |
| Large S3 Standard buckets without tiering | Buckets with at least 1 TiB in S3 Standard in the latest daily sample from the past 3 days, without enabled lifecycle transitions or expirations or signs of Intelligent-Tiering. Shows estimated monthly storage cost at regional list rates. Savings depend on object access patterns and stay unpriced. |
| EFS provisioned throughput above measured need | Standard EFS in Provisioned throughput mode at least as old as `-usage-days`, with complete daily DataRead/DataWrite/Metadata totals and hourly TotalIOBytes when Bursting is considered. Compares provisioned throughput above the 50 KiB/s-per-GiB baseline to Elastic and Bursting at live Price List rates (saving at least $10 and 20%). max I/O performance mode skips Elastic |
| EFS file systems nobody connects to | File systems with zero client connections in 14 days |
| Kinesis streams with no records | Provisioned shards ($10.95/mo each) and On-demand Standard streams ($29.20/mo) with nothing written or read in 14 days. Accounts on On-demand Advantage pay no per-stream fee, so their idle on-demand streams aren't reported. |
| OpenSearch and Elasticsearch domains past standard support | Since 2026-11-07 the oldest versions (Elasticsearch up to 7.8 except 5.6 and 6.8, OpenSearch 1.0-1.2 and 2.3-2.9) pay extended support equal to their instance price, so their instance bill doubled; the rest pay per normalized instance hour. Warned 180 days ahead |
| OpenSearch domains nobody searches or writes to | Domains with zero requests, searches and indexing in 14 days, priced with their nodes and storage |
| Stopped or idle Transfer Family servers | Stopped servers, and online servers that moved no bytes or files in 90 full days and today so far (`-usage-days` doesn't change the 90). An online server is medium when an older CloudWatch datapoint shows it existed before the 90 days, and low when CloudWatch has no datapoint at all, since it may be new. AWS bills each enabled protocol until the server is deleted: $219/mo in us-east-1, priced at the region's rate. The finding counts the service-managed users and SSH public keys a delete removes. |
| Route 53 Resolver endpoints with no queries | Inbound and outbound endpoints with no DNS query in 30 days (or the usage window, if longer) and today so far, while their health metric reported every day; outbound counts queries through rules shared with other accounts. $91.25/mo per IP address in us-east-1 (an endpoint has at least two), priced at the region's rate; endpoints on Outposts aren't judged |
| Direct Connect connections that carry nothing or are down | Dedicated and hosted connections that bill port-hours while down for 14+ days, up with no virtual interface series and no traffic, up with VIFs but near-zero traffic (likely standby, low confidence), or still requested/pending 90+ days after the LOA. VIF presence comes from CloudWatch AWS/DX only (DescribeVirtualInterfaces returns BGP keys and is never called). Priced from the region's Price List by capacity and billing mode (us-east-1 fallback: 1G dedicated $219/mo, 10G $1,642.50/mo); partner and colo fees on top, unpriced |
| Stopped or unattached Lightsail resources and load balancers with no instances | Stopped instances are priced at their plan, low confidence (AWS states a stopped rate only for Lightsail for Research). Unattached static IPs cost $0.005/hr after a one-hour grace period, unattached disks cost $0.10 per allocated GB per month, and load balancers with no instances list at $18/mo. Instance estimates use the exact regional bundle when available. |
| AppStream fleets with no sessions | Running WorkSpaces Applications fleets with zero in-use capacity across the usage window. Always-On and On-Demand rates reflect their different idle billing. Elastic fleets have no idle instance charge. |
| OpenSearch Ingestion pipelines with no incoming records | Active pipelines with zero observed records written to their buffers across the usage window. The estimate uses the configured minimum Ingestion OCUs at the regional list rate. Stopped pipelines consume no Ingestion OCUs. |
| OpenSearch data nodes with room to downsize | Daily data-node CPU and JVM peaks plus minimum free storage must fit one smaller same-family size with headroom. Requires a supported EBS configuration. Reserved or reservation-unknown configurations are left unpriced. |
| Provisioned Redshift clusters with room to downsize | Daily CPU and disk peaks must fit one smaller size or one fewer node with headroom. Covers supported provisioned cluster configurations. Reserved or reservation-unknown configurations are left unpriced. |
| Amazon MQ brokers with no messaging activity | ActiveMQ and RabbitMQ brokers whose connection, consumer, backlog and engine-specific metrics report zero over at least 14 full days. Broker instance estimates use the exact engine, deployment mode, instance type and region from the AWS Price List. Storage is billed separately. |
| App Runner services with no requests | Running services with no HTTP requests over the usage window, with service-level CPU utilization reported every full day. Pausing saves the memory charge for the minimum provisioned instances and makes the endpoint unavailable. Source images and logs can still bill. |
| DocumentDB elastic clusters with no connections or operations | Active elastic clusters with no customer connections or read/write operations over the window, with live storage reported every full day. A stopped elastic cluster still bills storage and AWS restarts it after seven days. Deletion saves vCPU-hours across all shard nodes and live storage measured by CloudWatch. Retained manual snapshots can still bill. |
| Shield Advanced subscriptions with no protected resources | Checks that Shield Advanced is subscribed and no protections are configured in the account. The published $3,000/mo rate applies once per consolidated billing family. A priced renewal opportunity requires a confirmed standalone account with auto-renew enabled. |
| CloudFront custom certificates using dedicated-IP SSL | Reports one finding per custom certificate set to dedicated-IP SSL across the account. AWS lists $600/mo per certificate, prorated hourly, even when multiple distributions share it. Check viewer compatibility before switching those distributions to SNI-only. |
| FSx file systems nobody reads or writes | Windows, Lustre, NetApp ONTAP and OpenZFS file systems with no client reads or writes in 30 days (or the usage window, if longer), on days CloudWatch has data for. High confidence when no client was connected either (ONTAP doesn't publish that, and Windows only at 32 MBps or more). Priced from the Price List for the file system's deployment and storage; third-generation ONTAP, Intelligent-Tiering storage and Lustre metadata IOPS aren't priced. A final backup on delete bills about $0.05/mo for each GiB used in us-east-1. |
| OpenSearch Serverless collection groups and collections nobody uses | An empty NextGen collection group held at a minimum above 0 OCUs (AWS bills it while the group exists); a NextGen group held above 0 while its collections had no request in 14 days (at 0 it scales to zero after 10 idle minutes); Classic collections with no request in 90 days, per group and per pool outside groups (a KMS key, vector search apart), their OCUs priced only when the whole pool is idle and their storage either way, and ones with no request in 14 days but some in 90 named as rarely used and kept; a NextGen collection with no request and no growth in its hot storage in 90 days, at that storage. Prices never count capacity that's gone since. A Bedrock knowledge base storing its vectors in a collection is named, with the order to delete in |
| SageMaker endpoints with no invocations | Real-time endpoints whose instances ran for 14 days with zero invocations (an ml.g5.xlarge instance is about $1,028/mo in us-east-1) |
| Synthetics canaries failing every run | Running canaries with zero successful scheduled runs on at least 30 full UTC days. Estimates run charges at regional list rates for `rate(...)` schedules; `cron(...)` schedules stay unpriced. Lambda, S3 and other related charges are outside the estimate. |
| Bedrock Provisioned Throughput with no invocations | InService model units with zero reported invocations over the usage window, or older than 15 days with no invocation metric under the ARN in the last two weeks. Prices only uncommitted model units with datapoints under the exact ARN. Shows renewal dates for commitments. |
| SageMaker notebook instances to review | InService notebook instances last modified at least 30 days ago. Skips instances with lifecycle configurations, which can stop idle notebooks. Low confidence because AWS documents no notebook usage metric. Estimates compute savings from stopping. EBS keeps billing and its cost is shown separately. |
| Kendra indexes with no queries | ACTIVE indexes with zero reported queries over the usage window, or older than 15 days with no query metric in the last two weeks. Prices the edition and additional query and storage capacity. GenAI Enterprise is low confidence because the metric may omit Retrieve traffic. |
| Comprehend real-time endpoints with no requests | In-service endpoints created and last modified before the usage window, with zero requests. Prices current inference units at the regional per-IU-second rate. At the us-east-1 list rate, one unit costs $1,314/mo until the endpoint is deleted. |
| Glue interactive sessions and development endpoints left READY | READY interactive sessions whose CreatedOn and IdleTimeout still leave billable DPU time (priced as hours left until the idle timeout ends it; a statement would reset that timer). READY legacy development endpoints unmodified for 7+ days (low confidence; priced per DPU-hour × 730). Stopping or deleting ends the DPU-hour bill. |
| EMR Serverless applications paying for warm workers with no job runs | STARTED applications with pre-initialized capacity, no active or recently submitted batch or streaming jobs and worker data on every full day. Prices the observed started time projected monthly, or 730 hours/month with auto-stop off. |
| Neptune Analytics graphs with no queries | AVAILABLE graphs with daily graph metrics and no OpenCypher query activity. Shows the primary’s running cost and the portion saved by stopping. An absent query series gives an unpriced, low-confidence finding. |
| Keyspaces tables with underused provisioned throughput | Both reads and writes at or below 25% of provisioned capacity. Compares a lower capacity floor with on-demand at the measured usage. Daily and recent provisioned metrics prove coverage. Missing intervals in complete consumption reads count as zero. Multi-Region tables remain unpriced. |
| Redshift clusters nobody connects to | Provisioned clusters with zero database connections in 14 days: pause them and the node bill stops (no pause is offered for DS2, a retired node type, or for a cluster AWS can't pause: outside a VPC, with an HSM or with automated snapshots off; the finding says what to do instead) |
| Transit Gateway attachments with no traffic | Attachments with zero bytes in or out in 14 days, $36.50/mo each |
| ElastiCache clusters nobody reads or writes | Redis OSS, Valkey and Memcached clusters (whole replication groups) with zero commands on every node in 14 days |
| MSK clusters with no messages | Kafka clusters whose brokers took in and sent out nothing in 14 days, priced with brokers and storage |
| Client VPN endpoints nobody connects to | Endpoints with no connections and no traffic in 14 days, $73/mo per associated subnet |
| RDS databases nobody connects to | DB instances with no connection in any CloudWatch sample for 14 days while running, priced from the Price List (read replicas, their sources and cluster members are left out) |
| RDS read replicas nobody reads from | Same-Region RDS read replicas (not Aurora) with no connections in the usage window while running, priced as a standard DB instance (cross-Region disaster-recovery replicas, mounted replicas and chained replicas are left out) |
| RDS databases a class size bigger than their peak load needs | Available MySQL, MariaDB and PostgreSQL DB instances whose hourly peaks fit one class down in the same family. Requires readings on every full UTC day of the usage window, projected CPU and used memory at or below 50% of target, and total peak read and write throughput within 50% of fixed EBS bandwidth or 10% of burst bandwidth. Prices use the regional On-Demand compute difference for the same deployment option. Active reservations leave the finding unpriced. Resize in the maintenance window after reviewing memory settings |
| RDS io1 storage that costs less as gp3 | Standalone io1 DB instances (not Aurora or a Multi-AZ DB cluster member) on MySQL, MariaDB, PostgreSQL, Db2, Oracle or SQL Server whose hourly ReadIOPS, WriteIOPS and throughput peaks fit gp3 with 20% headroom. Compares regional io1 and gp3 storage list prices at the target gp3 IOPS and MiB/s. The storage change is online but runs through storage-optimization |
| Aurora, Multi-AZ, DocumentDB and Neptune DB clusters nobody connects to | Provisioned Aurora (MySQL, PostgreSQL), Multi-AZ DB clusters (MySQL, PostgreSQL), DocumentDB and Neptune clusters with no client connection on any instance over the usage window, priced from the instance hours (a Multi-AZ DB cluster once, at its three-instance rate); storage isn't priced |
| Aurora clusters on the costlier storage configuration | Provisioned Aurora MySQL and PostgreSQL clusters that could save at least $20/month by switching between Standard and I/O-Optimized. Compares daily volume I/O with the regional list-price difference for the cluster's storage and all member instances. Skips Global Databases, Serverless members and clusters already flagged as idle |
| Classic Load Balancers with no traffic | Classic Load Balancers with instances in service and no requests or bytes in 14 days, $18.25/mo each |
| Network Firewalls with no traffic | Firewalls with no traffic in 14 days, $288/mo per endpoint, less the NAT gateway hours they waive |
| EC2 instances idle every day | Running On-Demand instances under 2% average CPU, with no CPU sample above half of one vCPU (at most 10%), and 5 MB of network on every day of 14, priced by their exact billing code (unpriced in a Capacity Reservation, which keeps billing after a stop); load balancer targets (by instance or IP) are low; Spot, fleets, Auto Scaling, EKS, ECS, EMR, Batch, Beanstalk, Karpenter and service-run instances are left out |
| API Gateway caches nothing uses | REST API caches with no hits and no misses in 14 days (by API name and stage; with no requests at all, low) |
| Disks attached to running instances with no reads or writes | Data disks (not the root disk) with no read and no write on any day of 14, priced in full with the most a snapshot would cost; EMR, Multi-Attach and Outposts disks are left out, Kubernetes and Auto Scaling disks are low |
| EBS volumes with excess provisioned IOPS or throughput | gp3, io1 and io2 volumes attached to one Nitro instance, at least 14 days old. Uses daily peaks across the full `-usage-days` window, requires zero IOPS and throughput throttling, and reports reductions worth at least $5/mo at list prices. The online Elastic Volumes change is for manual review. |
| EMR clusters that did no work | Running or waiting clusters whose YARN ran no task or job at any 5-minute check in 14 days, with no step run, and EMR's own idle signal and HDFS agreeing; priced as EC2 plus the EMR fee of their nodes. HBase, Presto (PrestoSQL) and Trino clusters are left out, notebook clusters are low |
| EMR clusters running previous-generation instances | Counts actual running nodes by type across groups and mixed fleets. Estimates the Linux EC2 On-Demand price difference for comparable newer types at 730 hours per month, assuming the per-instance EMR fee stays the same. If idle EMR already prices the cluster, the replacement estimate is shown as evidence. |
| EMR clusters with no auto-termination policy | Active clusters on EMR 5.30+ or 6.1+ with no auto-termination policy and step concurrency left on (not auto-terminate after the last step); unpriced because idle hours are unknown; skipped when idle-emr already reported the cluster |
| EKS clusters whose nodes are held by requests pods don't use | Clusters where pod requests fill most of the nodes but pods use half of that or less even in the busiest 5 minutes of 14 days (Container Insights, each node weighed by its capacity, with 90% of the window covered): what requests sized to use (+50% CPU, +25% memory) would save in nodes, at most half the fleet; low unless every node is Karpenter's, of one type and On-Demand; with enhanced Container Insights, which namespaces hold the requests |
| EKS managed node groups that can run on fewer nodes | `eks-nodegroup-underused` uses the same Container Insights series to size active, single-type On-Demand groups for the busiest five minutes. Each running node must cover 90% of the window. The target keeps requests within 85% of capacity and use within 60%, with at least one node per zone in use. The estimate starts at $20/mo and is unpriced if a Reserved Instance or Savings Plan may cover the capacity. Review pod placement and disruption budgets before changing the scaling configuration. The ledger verifies the desired size or deletion. |
| MemoryDB clusters nobody reads or writes | Clusters with no command of any kind on any node in 14 days, priced per node-hour by node type and engine; members of a Multi-Region cluster are low |
| Multi-AZ RDS for non-production tags | Standalone Multi-AZ DB instances (not Aurora, SQL Server or a cluster member) tagged for dev, test, staging or sandbox via `env`, `environment`, `stage` or `tier`. Prices the Single-AZ delta for the same class and storage. Provisioned IOPS and throughput are excluded. |
| Burstable EC2 instances paying surplus CPU credits | Running On-Demand Linux and Windows t2, t3, t3a, t4g, t8i and t9g instances (not nano or micro) with positive CPUSurplusCreditsCharged over at least seven full UTC days. Compares surplus cost with moving to a same-size fixed-performance type; savings under $5/mo are skipped. |
| RDS Proxies with no client connections | Available proxies with a daily ClientConnections maximum of zero on every full UTC day of the window (14 by default). The live price uses each target instance’s vCPU count, with a 2-vCPU minimum per instance. Aurora Serverless v2 and unknown target classes are unpriced. |
| DAX clusters with no requests | Available clusters with a daily TotalRequestCount sum of zero on every full UTC day of the window (14 by default). The live node-hour rate is multiplied by the cluster’s total node count. |
| Idle CloudHSM cluster | ACTIVE clusters with at least one ACTIVE HSM and a daily HsmSessionCount maximum of zero on every full UTC day for each HSM (14 by default). Priced per HSM-hour from the CloudHSMv2 offer; empty clusters are skipped. |
| Idle Amazon MWAA environment | AVAILABLE environments created before the window with SchedulerHeartbeat every full day, RunningTasks and QueuedTasks at zero, and no task successes or failures in the window. Priced by environment class; extra schedulers, workers and web servers are not included in the estimate. |
| Redshift manual snapshots of deleted clusters | Available manual snapshots owned by the scanned account, older than 30 days, whose source cluster is gone. Cross-region copies are skipped. The estimate uses the live first paid tier and the snapshot’s own blocks. Deletion may free additional shared blocks. |
| WAFv2 web ACLs with nothing attached | Regional ACLs with zero attachments across every resource type. When scanning us-east-1, CloudFront ACLs are checked against the account's distributions. The estimate uses live web ACL and rule rates through 2027-01-31. From 2027-02-01, findings are unpriced. |
| WorkSpaces on the wrong billing mode | AlwaysOn desks used lightly enough that AutoStop hourly billing would be cheaper, or AutoStop desks used heavily enough that AlwaysOn would be cheaper, from five-minute UserConnected over up to 30 days (skipped when unused-workspace already applies). Priced from live AlwaysOn, AutoStop monthly and AutoStop hourly rates; at least $5/mo savings |
| Site-to-Site VPN connections with every tunnel down | Every tunnel down in every CloudWatch sample for 14 days. Unpriced: $36.50/mo standard, $7.30 on a VPN Concentrator, $438 with large tunnels, and only EC2 can tell which (that call also returns the tunnel keys, so costhound never makes it) |
| AWS Cost Optimization Hub: rightsize, idle, Graviton | AWS's own recommendations at your real prices, without the duplicates of the checks above |
| AWS Compute Optimizer rightsizing (when the hub is off) | Compute Optimizer's over-provisioned EC2, Auto Scaling, EBS, Lambda, RDS and ECS advice, plus idle recommendations, when Cost Optimization Hub isn't on (the hub already includes it when it is) |
| Savings Plans and Reserved Instances paid for but not used | Active commitments whose Cost Explorer utilization over the last 30 days stayed below 95% and left at least $5/mo unused (about $0.01 per Cost Explorer request on your bill; skipped when there are no active commitments or with `-no-cost-explorer`) |

</details>

### Team

| Check | What it finds |
|---|---|
| Savings Plans and Reserved Instances to buy | Commitment recommendations, shown separately: rightsize first, then commit |
| Reserved Instances and Savings Plans about to end | EC2, RDS, ElastiCache, OpenSearch and Redshift reservations and Savings Plans that end within 30 days, or ended within the last 30, unless a renewal is queued for all of it: not waste, but a cliff in next month's bill (Cost Explorer utilization for underused commitments is a Pro check; about $0.01 per request, only when active commitments exist) |
| Databases (incl. Aurora clusters), non-production EC2 instances and Auto Scaling groups idle at the same hours every week | RDS instances, provisioned Aurora DB clusters (stop/start the whole cluster) and Redshift clusters with no connections, EC2 instances tagged dev, test, qa, staging or sandbox, and non-production On-Demand Auto Scaling groups (not EKS, ECS, Beanstalk, EMR or Karpenter) with no warm pool and no recurring schedule already, idle in the same stretches of every week (nights, weekends) over the last four weeks, read hour by hour by group, instance or cluster member, and busy at other hours: what a stop-and-start or scale-to-0 schedule saves (instance hours only), with the schedule's commands and their rollback. Ones a reservation, a Savings Plan or a Capacity Reservation bills anyway are flagged, not priced. Aurora: skips global database members, cross-Region replicas, Limitless, Serverless v2 members and Multi-AZ DB clusters; AWS starts a stopped cluster again after seven days |

CI gates for GitHub Actions (AWS, Azure, GCP): [docs/ci.md](docs/ci.md).

Every enabled region is scanned in parallel. Regions your account can't use are reported once, not as errors.

## Run

       $8.00/mo  us-east-1      vol-0123456789abcdef0
      Unattached EBS volumes: gp3, 100 GiB, attached to nothing; created 2026-11-01 (30 days ago)
      ch_42906ff018 · confidence high
```

## See it in your browser

Run this with Pro or Team.

```sh
costhound -html report.html
```

Open `report.html` to sort and filter findings and see what each fix could save. [Live demo](https://costhound.dev/demo.html).

## Plans

| Plan | What you get |
|---|---|
| Free | 43 AWS checks, with text and JSON reports. |
| Pro | 103 more AWS checks, 107 Azure and 82 Google Cloud checks in preview, HTML reports and fix bundles. |
| Team | 3 more AWS checks, AWS Organization scans, a local dashboard and CI gates. |

[Pricing](https://costhound.dev/pricing)

## Safe by design

- Scans are read-only. costhound refuses every write call before sending it.
- Reports stay on your machine unless you share them. No telemetry.
- You review each fix and decide whether to run it.

## More

- [Installation and download checks](docs/install.md)
- [Commands, flags and reports](docs/usage.md)
- [Permissions and safety](docs/permissions.md)
- [Fix bundles](docs/fix-bundles.md)
- [How prices are estimated](docs/prices.md)
- [Plan details and AWS checks](docs/plans.md)
- [All checks by cloud and plan](docs/checks.md)
- [Azure setup and checks](docs/azure.md)
- [Google Cloud setup and checks](docs/gcp.md)
- [CI gates](docs/ci.md)
- [Development](docs/development.md)

## License

- Free code uses the [MIT license](LICENSE).
- Pro and Team use the commercial license (`LICENSE-PRO`).
