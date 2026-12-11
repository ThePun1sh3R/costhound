# How a scan scales

What one scan of a populated account takes: API calls, CloudWatch metrics, memory, and what that means in time and money on real AWS.

The numbers come from `scripts/scale-moto.sh`, an opt-in probe (not part of `make test` or `make e2e`). It seeds moto, a local AWS emulator, with resources in three regions (us-east-1, eu-west-1, eu-north-1), runs the official binary once with `-json -no-cost-explorer`, and reads the report's own call log. It never touches real AWS.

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
| S3 GetBucketLifecycleConfiguration, GetBucketVersioning, ListMultipartUploads | 3 calls per bucket, one after another | 3,000 calls |
| S3 GetObjectLockConfiguration | 1 more per versioned bucket that keeps every old version | up to 1,000 calls |
| S3 GetBucketLocation | 1 per bucket, only when ListBuckets gives no region (moto does not; AWS does) | 0 on AWS |
| DynamoDB DescribeTable | 1 per table (ListTables returns names only) | 1,000 calls |
| ELB DescribeTargetHealth | 1 per target group attached to a load balancer | 1,000 calls |
| ELB DescribeListeners, DescribeRules | 1 per application load balancer with no targets, 1 per listener of those | small: only empty load balancers |
| CloudWatch Logs DescribeLogGroups | 1 per 50 log groups (the API's biggest page) | 20 calls |
| CloudWatch GetMetricData | 1 per 500 metrics, per group of checks | see below |

EBS volumes, snapshots, instances, Elastic IPs, NAT gateways, RDS instances and Lambda functions cost no extra calls: one list call per region returned all of them.

Not seeded here, read from the code: ECR reads one lifecycle policy and one image list per repository (`internal/inventory/extras.go` loadRepos).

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

## Not fixed

- The S3 reads run one bucket after another. With 1,000 buckets that is 3,000 or more calls in a row, the slowest part of a big scan, and the one that can pass the default `-timeout 10m`. Reading several buckets at once would fix it; it is not a small change.
- DynamoDB DescribeTable and ELB DescribeTargetHealth are one call per item with no batch API. They could also run several at once.
- EC2 DescribeVolumes, DescribeInstances and DescribeSnapshots send no page size, so each returns everything in one answer. That is the fewest calls, but AWS recommends paging for very large accounts. Left as it is.

## Real AWS: time

Not measured. Within a region the scan makes its calls one after another; regions run six at a time (`-concurrency`). So the time is about the calls of the busiest region times the time per call. Taking 0.1 to 0.3 seconds per call, which is an assumption:

- The 759-resource account: 232 calls in the busiest region, about 25 to 70 seconds.
- The 1,518-resource account: 336 calls, about 35 to 100 seconds.
- An account with 1,000 S3 buckets: add 3,000 calls, 5 to 15 minutes. Run it with `-timeout 30m`.

Real accounts use services moto lacks, so expect more calls than here. Throttling would make it slower; the scan retries up to 8 times.

## Real AWS: cost

Only two kinds of read cost money, billed by AWS to the scanned account.

- CloudWatch GetMetricData: $0.01 per 1,000 metrics requested (US East; the price in [plans.md](../plans.md), not looked up again for this page). 2,088 metrics is about $0.02 a scan; 4,188 is about $0.04. S3 buckets weigh most: 1,000 buckets is 27,000 metrics, about $0.27.
- Cost Explorer: usually one to seven requests at $0.01 each. `-no-cost-explorer` turns them off.

The list and describe calls are free.

## Limits of this probe

- Moto does not implement about 30 of the operations the scan calls, so those checks read nothing here. The Price List reads fail on moto too.
- The probe answers every metric query with an empty series (an account that did nothing). Checks that read more after seeing usage did not make those reads.
- Every resource is made to look 120 days old so the age rules of the checks pass.
