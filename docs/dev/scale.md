# How a scan scales

What one scan of a populated account takes: API calls, CloudWatch metrics, memory, and what that means in time and money on real AWS.

The numbers come from `scripts/scale-moto.sh`, an opt-in probe (not part of `make test` or `make e2e`). It seeds moto, a local AWS emulator, with resources in three regions (us-east-1, eu-west-1, eu-north-1), runs the official binary once with `-json -no-cost-explorer`, and reads the report's own call log. It never touches real AWS.

The numbers are from the official release build, which runs every AWS check. A build from the open-source tree runs only the open-source checks, so it makes fewer calls and requests fewer metrics.

```
make build && scripts/scale-moto.sh                  # about 760 resources
SCALE_FACTOR=2 SCALE_OUT=.e2e/scale-f2 scripts/scale-moto.sh   # twice that
```

## What was measured (2026-12-12, moto 5.2.5)

Seeded per region at factor 1: 20 EC2 instances (8 stopped), 80 EBS volumes, 40 snapshots, 12 Elastic IPs, 2 NAT gateways, 60 log groups, 4 load balancers, 5 RDS instances, 3 RDS snapshots, 14 S3 buckets, 5 DynamoDB tables, 10 Lambda functions.

| | 759 resources | 1,518 resources |
|---|---|---|
| API calls | 573 | 801 |
| Calls in the busiest region (us-east-1, with the global reads) | 232 | 336 |
| API calls without GetBucketLocation (AWS makes none of them, see below) | 531 | 717 |
| Calls in each other region | 170 | 232 |
| GetMetricData calls | 27 | 33 |
| Metrics requested | 2,088 | 4,188 |
| Peak memory | 177 MiB | 183 MiB |
| Findings | 366 | 726 |
| Wall time on moto | 94 s | 95 s |

The moto wall time says nothing about AWS. Almost all of it is the scan retrying about 25 operations that moto does not implement (it answers 500, the scan tries 8 times). On AWS those calls answer the first time.

About 105 of the calls per region are the fixed cost: one list call per service, the same for an empty account. The rest grows with the account.

## What grows with the account

Doubling the resources changed only these calls:

| Call | Grows by | At 1,000 of them |
|---|---|---|
| S3 GetBucketLifecycleConfiguration, GetBucketVersioning | 2 calls per bucket, 8 buckets at a time, for the whole account before any region starts | 2,000 calls |
| S3 ListMultipartUploads | 1 per bucket with no rule that aborts unfinished uploads, inside the bucket's region | 1,000 calls |
| S3 GetBucketLocation | 1 per bucket, only when ListBuckets gives no region (moto does not; AWS does) | 0 on AWS |
| DynamoDB DescribeTable | 1 per table (ListTables returns names only) | 1,000 calls |
| ELB DescribeTargetHealth | 1 per target group attached to a load balancer | 1,000 calls |
| ELB DescribeListeners, DescribeRules | 1 per application load balancer with no targets, 1 per listener of those | small: only empty load balancers |
| CloudWatch Logs DescribeLogGroups | 1 per 50 log groups (the API's biggest page) | 20 calls |
| CloudWatch GetMetricData | 1 per 500 metrics, per group of checks | see below |

EBS volumes, snapshots, instances, Elastic IPs, NAT gateways, RDS instances and Lambda functions cost no extra calls: one list call per region returned all of them.

Not seeded here, read from the code:

- S3 buckets with unfinished uploads: up to 20 list requests per bucket (ListMultipartUploads and ListParts together; `internal/inventory/s3_retained_storage.go`).
- S3 versioned buckets that keep every old version: 1 GetObjectLockConfiguration and up to 20 ListObjectVersions requests per bucket.
- ECR: one lifecycle policy read and one image list per repository (`internal/inventory/extras.go` loadRepos).

Metrics requested per resource, from the probe's count:

| Resource | Metrics |
|---|---|
| S3 bucket | 27 (BucketSizeBytes for 26 storage classes, NumberOfObjects) |
| Lambda function | 7 |
| RDS instance | about 6 |
| NAT gateway | 5 |
| Running EC2 instance | 4 |
| EBS volume | 1 on average (3 or 4 each, for the volumes a check reads) |
| Application load balancer | 3 |
| DynamoDB table | 2 |
| Log group | 1 |

## Fixed in this change

- CloudWatch DescribeAlarms asked for the default page of 50 alarms; it now asks for 100, the most the API gives (`internal/inventory/alarms.go`, `internal/inventory/global.go`). Half the calls for an account with many alarms.
- ECR DescribeRepositories and DescribeImages asked for the default page of 100; they now ask for 1,000 (`internal/inventory/extras.go`). A repository with 5,000 untagged images takes 5 calls, not 50.

Both limits are from the AWS API reference; they were not checked against live AWS in this change.

## Reads that run side by side

The per-item reads run several at a time (`internal/inventory/read_items.go`): S3 bucket reads (lifecycle and versioning before the regions, unfinished-upload and old-version listings inside them), ECR repositories and DynamoDB tables 8 at a time; ELB target health and listeners 4 at a time, because a failed target-health read drops the region's load balancers (a failed listener read marks the rest unknown). The list calls of each service still run one after another.

This changes the time, not the calls: every call count measured on this page is the same. With 1,000 buckets the 2,000 reads before the regions are still the longest wait, about 250 calls in a row.

## Not fixed

- EC2 DescribeVolumes, DescribeInstances and DescribeSnapshots send no page size, so each returns everything in one answer. That is the fewest calls, but AWS recommends paging for very large accounts. Left as it is.

## Real AWS: time

Not measured at this size. These are estimates from the emulator's call counts, the time per call of small real scans and the number of reads the code runs at once. The measured call counts above do not change.

The order of a scan: first the lifecycle and versioning reads of every bucket in the account, 8 buckets at a time; then the regions, six at a time (`-concurrency`). Inside a region the list calls run one after another and the per-item reads 8 (ELB 4) at a time. So the time is about:

- before any region: (buckets x calls per bucket / 8) x time per call;
- then the calls in a row of the busiest region: its list calls plus its per-item reads divided by 8 (ELB 4), times the time per call.

Time per call: 0.26 to 0.41 seconds, from ten scans of a near-empty account run from a laptop (whole scan divided by the calls of its one region). A bigger account or a slower network can differ; throttling makes it slower (the scan retries up to 8 times), and reads running side by side make throttling likelier. The S3 upload and old-version listings are not retried: a throttled one leaves that bucket's figure out and shows as a skip.

| Account | Calls in a row | Time |
|---|---|---|
| 759 resources, `-regions` set to its three regions | about 150 | 40 seconds to 1 minute |
| 1,518 resources, `-regions` set to its three regions | about 170 | 45 to 70 seconds |
| Empty account, every enabled region (the default; usually 17) | about 315 | about 2 minutes |
| 1,518 resources, every enabled region | about 380 | 1.5 to 2.5 minutes |
| 1,000 S3 buckets in one region, `-regions` set to it | about 550 | 2.5 to 4 minutes |
| 1,000 S3 buckets, every enabled region | about 760 | 3.5 to 5 minutes |

How the rows add up:

- 759 resources: 42 buckets x 2 reads / 8 is about 11 calls before the regions; the busiest region's 162 calls (the measured 232 less 42 GetBucketLocation and its 28 bucket reads) hold 31 per-item reads (14 ListMultipartUploads, 5 DescribeTable, 4 each of DescribeTargetHealth, DescribeListeners and DescribeRules) that now take about 6 in a row.
- 1,518 resources: 84 buckets x 2 / 8 is about 21; the busiest region's 196 calls (the measured 336 less 84 GetBucketLocation and its 56 bucket reads) hold 62 per-item reads that take about 12.
- 1,000 buckets: 2,000 reads / 8 is about 250 before the regions; inside the region 1,000 ListMultipartUploads / 8 is about 125, plus about 55 GetMetricData calls (27,000 metrics, 500 a call, one after another) and the region's fixed calls (about 105, a few more in us-east-1). By this estimate that fits the default `-timeout 10m`. Versioned buckets that keep every old version add a GetObjectLockConfiguration each before the regions and up to 20 ListObjectVersions each inside them, and buckets with many unfinished uploads up to 20 list requests each, still 8 buckets at a time; with hundreds of those, run it with `-timeout 30m` or more: full pages of versions answer slower than the small calls timed here.

Without `-regions` the scan reads every region enabled in the account, about 105 fixed calls each, so 17 regions add about two more rounds of 105 calls to the busiest one.

Real accounts use services moto lacks, so expect more calls than here.

## Real AWS: cost

AWS bills three kinds of read to the scanned account. The prices are AWS's published ones; they were not re-checked against the live Price List when this page was written.

- CloudWatch GetMetricData: $0.01 per 1,000 metrics requested in US East ([CloudWatch pricing](https://aws.amazon.com/cloudwatch/pricing/)). 2,088 metrics is about $0.02 a scan; 4,188 is about $0.04. S3 buckets weigh most: 1,000 buckets is 27,000 metrics, about $0.27.
- Cost Explorer: usually one to seven requests at $0.01 each, more when results run to extra pages. `-no-cost-explorer` turns them off.
- S3 requests: the per-bucket reads are billed like any S3 request, in us-east-1 about $0.005 per 1,000 list requests and $0.0004 per 1,000 of the others ([S3 pricing](https://aws.amazon.com/s3/pricing/)). 1,000 buckets is under a cent; buckets with many unfinished uploads or old versions add up to 20 list requests each.

CloudWatch ListMetrics is billed at $0.01 per 1,000 requests beyond its free tier; a scan makes a handful. The other list and describe calls are free.

## Limits of this probe

- Moto does not implement about 30 of the operations the scan calls, so those checks read nothing here. The Price List reads fail on moto too.
- The probe answers every metric query with an empty series (an account that did nothing). Checks that read more after seeing usage did not make those reads.
- ListMetrics was answered with no metrics, so checks that list metrics first asked for nothing more.
- Every GetMetricData answer fit in one page. On AWS a long or busy series can take more pages, each one more call.
- No bucket had versioning, unfinished uploads or a lifecycle rule, so the extra S3 list requests above were not made.
- Every resource is made to look 120 days old so the age rules of the checks pass.
