# GCP checks: what a real project can prove

`scripts/real-gcp-smoke.sh` plants small leftovers in a real GCP project and
checks that costhound reports them. This page lists all 86 GCP checks with what
it takes to make each one fire for real. The triggers are read from each
check's code, not from its name. Prices are list prices from costhound's own
snapshot (us-central1, 2026-11-29).

## Status

| Status | Meaning | Checks |
|---|---|---|
| planted-now | fires on a resource created minutes ago | 10 |
| planted-aged | fires only after N days of age or metric history | 62 |
| cannot-plant-purchase | needs a 1 or 3 year purchase that can't be cancelled | 2 |
| blocked-by-trial | a free-trial project may not create it | 2 |
| too-expensive | the smallest resource is over about $0.50 an hour | 4 |
| other | see the row | 6 |

The script plants all 10 planted-now checks (`--stage compute`, `sql`, `gke`)
and the 7 cheapest planted-aged checks (`--aged`, read back with
`--check-aged`). The other 55 planted-aged checks are not planted: each row
says what would have to run and for how long.

How the days are counted: a metric check needs a point for every whole UTC day
of its window (14 days for idle, 30 for oversized, 28 for off-hours), and the
resource has to be older than the window, so "16 days" means 14 whole days plus
the day it was created and the day of the scan. The age checks (disks 7 days,
snapshots and images 1 day) count from the creation time. `--check-aged` uses
the same day numbers, counted from the moment the planting finished. A resource with a day missing
is skipped, not reported.

## The checks

| # | Check | Status | What makes it fire | Script |
|---|---|---|---|---|
| 1 | gcp-unattached-disk | planted-aged | 7 days: a disk attached to nothing for 7 days (no option shortens it) | aged: 10 GiB pd-standard |
| 2 | gcp-retained-disk | planted-aged | 7 days: the disk of a stopped VM, 7 days old (reported without a price) | aged: stopped e2-micro |
| 3 | gcp-unused-public-ip | planted-now | a reserved static IPv4 with no user, regional or global | compute |
| 4 | gcp-public-ipv4-in-use | planted-now | a running VM with a public IPv4, or a stopped VM keeping a static one | compute |
| 5 | gcp-idle-running-vm | planted-aged | 16 days: a running VM that is not shared-core (n1-standard-1, $0.0475/h) left idle | no: about $18 |
| 6 | gcp-vm-off-hours | planted-aged | 30 days: a non-production VM with the same busy hours every week for 4 weeks (always idle gives nothing) | no: needs a weekly load |
| 7 | gcp-oversized-running-vm | planted-aged | 32 days: a multi-core VM with low but not idle use for 30 days | no |
| 8 | gcp-cheaper-family-vm | planted-aged | 32 days: an N2 VM of 4 vCPU or more ($0.19/h), saving at least $10 a month | no: about $150 |
| 9 | gcp-cud-to-buy | planted-aged | 32 days: a VM running 30 days without a restart, no other finding on it, saving at least $10 a month | no |
| 10 | gcp-commitment-expiring | cannot-plant-purchase | a committed use discount near its end: 12 months minimum, no cancel | no |
| 11 | gcp-commitment-underused | cannot-plant-purchase | a committed use discount larger than the use: 12 months minimum, no cancel | no |
| 12 | gcp-idle-mig | planted-aged | 16 days: a fixed-size group of VMs that are not shared-core, idle | no: about $18 |
| 13 | gcp-oversized-mig | planted-aged | 32 days: the same group with low use for 30 days | no |
| 14 | gcp-mig-off-hours | planted-aged | 30 days: a non-production group busy the same hours every week | no: needs a weekly load |
| 15 | gcp-idle-ssd-to-balanced | planted-aged | 16 days: a pd-ssd data disk on a running VM, almost no I/O for 14 days | aged: 10 GiB pd-ssd on a running e2-micro |
| 16 | gcp-idle-public-nat | planted-aged | 16 days: a Cloud NAT gateway with 14 days of zero traffic points | no: an unused gateway may send no points at all |
| 17 | gcp-nat-data-processing | planted-aged | 16 days: about 15 GiB a day through a NAT gateway for 14 days ($20 a month of processing) | no: about $10 plus egress |
| 18 | gcp-idle-http-forwarding-rule | planted-now | a classic global HTTP rule whose backend service has no backends | compute |
| 19 | gcp-idle-classic-vpn-tunnel | planted-aged | 16 days: a classic VPN tunnel ($0.05/h) with no traffic | no: about $19 |
| 20 | gcp-idle-cloudsql-postgres | planted-aged | 16 days: a running PostgreSQL instance with no connections | no |
| 21 | gcp-oversized-cloudsql | planted-aged | 32 days: a dedicated-core instance with low CPU for 30 days | no |
| 22 | gcp-idle-cloudsql-replica | planted-aged | 16 days: a read replica nobody reads | no |
| 23 | gcp-cloudsql-ha-nonprod | planted-now | a running regional (HA) instance labelled env=dev | sql |
| 24 | gcp-cloudsql-enterprise-plus-unneeded | planted-aged | 32 days: an Enterprise Plus instance with low use for 30 days | no |
| 25 | gcp-cloudsql-off-hours | planted-aged | 16 days or more: an instance busy the same hours every week, saving at least $10 a month | no: needs a weekly load |
| 26 | gcp-stopped-cloudsql-storage | planted-now | a stopped PostgreSQL instance (activation policy NEVER) that still has its disk | sql |
| 27 | gcp-cloudsql-extended-support | planted-now | a running MySQL 5.6/5.7 or PostgreSQL 9.6 to 13 (priced), or one whose extended support starts within 180 days (forecast, no price) | sql |
| 28 | gcp-idle-memorystore-redis | planted-aged | 16 days: a Basic Redis instance (1 GiB, $0.049/h) with no clients | no: about $19 |
| 29 | gcp-oversized-memorystore-redis | planted-aged | 32 days: a Redis instance using little of its memory | no |
| 30 | gcp-idle-filestore | planted-aged | 16 days: a Filestore share (1 TiB minimum, $0.22/h) with no I/O | no: about $86 |
| 31 | gcp-oversized-filestore | planted-aged | 32 days: a share of 1280 GiB or more, mostly empty | no |
| 32 | gcp-idle-cloudrun-min | planted-aged | 16 days: a Cloud Run service with a minimum instance and no requests ($0.013/h) | no: about $5, the next one worth adding |
| 33 | gcp-oversized-cloudrun | planted-aged | 32 days: a service with low use, saving at least $15 a month | no |
| 34 | gcp-empty-gke-regional | planted-now | a running regional Standard cluster with no autoscaling whose node pools' instance groups add up to 0 nodes ($0.10/h fee); `initialNodeCount` is ignored, and the cluster is not judged when a pool's instance groups could not be read, whatever `currentNodeCount` says | gke |
| 35 | gcp-gke-nodepool-underrequested | planted-aged | 16 days: a node pool whose pods request little of it | no |
| 36 | gcp-gke-nodepool-underused | planted-aged | 16 days: a node pool with low CPU and memory use | no |
| 37 | gcp-gke-autoscaler-min-count | planted-aged | 16 days: an autoscaled pool that sits at its minimum | no |
| 38 | gcp-gke-nodepool-off-hours | planted-aged | 30 days: a non-production pool busy the same hours every week | no: needs a weekly load |
| 39 | gcp-gke-overrequested | planted-aged | 16 days: workloads that request much more than they use | no |
| 40 | gcp-spot-candidate-nonprod | planted-now | on-demand VMs labelled env=dev in a fixed-size group, or a GKE node pool of an env=dev cluster | compute, gke |
| 41 | gcp-gke-extended-support | planted-now | a cluster on the Extended channel whose version is past standard support (priced, $0.50/h) or will be within 180 days (forecast, no price) | gke |
| 42 | gcp-idle-composer | planted-aged | 16 days: a Composer 2 environment ($0.35/h and up) with no DAG runs | no: about $135 |
| 43 | gcp-idle-vertex-endpoint | planted-aged | 16 days: a Vertex AI endpoint with a deployed model and no predictions | no |
| 44 | gcp-idle-spanner | planted-aged | 16 days: a Spanner instance (100 processing units, $0.03/h) with no queries | no: about $12 |
| 45 | gcp-oversized-spanner | planted-aged | 32 days: an instance of 200 processing units or more with low CPU | no |
| 46 | gcp-idle-alloydb | planted-aged | 16 days: an AlloyDB instance (2 vCPU, $0.31/h) with no connections | no: about $120 |
| 47 | gcp-oversized-alloydb | planted-aged | 32 days: an AlloyDB instance with low CPU | no |
| 48 | gcp-idle-bigtable | too-expensive | 16 days of an idle Bigtable node at $0.65/h | no |
| 49 | gcp-oversized-bigtable | too-expensive | 32 days of Bigtable nodes at $0.65/h each | no |
| 50 | gcp-idle-dataproc | planted-aged | 16 days: a Dataproc cluster with no jobs | no |
| 51 | gcp-old-snapshot | planted-aged | 1 day: a snapshot at least 1 day old, scanned with `-snapshot-age 1` | aged |
| 52 | gcp-idle-cloudsql-mysql | planted-aged | 16 days: a running MySQL instance with no connections | no |
| 53 | gcp-idle-memorystore-redis-standard | planted-aged | 16 days: a Standard Redis instance (1 GiB, $0.064/h) with no clients | no: about $25 |
| 54 | gcp-idle-ha-vpn-tunnel | planted-aged | 16 days: an HA VPN tunnel ($0.05/h) with no traffic | no: about $19 |
| 55 | gcp-idle-interconnect-attachment | other | needs a real Dedicated or Partner Interconnect circuit | no |
| 56 | gcp-large-standard-bucket-no-lifecycle | planted-aged | 4 days: 1 TiB or more of Standard objects in a bucket with no lifecycle rule | no: 1 TiB to upload |
| 57 | gcp-cold-standard-bucket | planted-aged | 32 days: about 500 GiB of Standard objects nobody reads for 31 days | no: 500 GiB to upload |
| 58 | gcp-multiregion-bucket-nonprod | planted-aged | 4 days: a multi-region bucket labelled env=dev with objects in it, once the daily size metric has 3 days | aged: a few MiB in a US bucket |
| 59 | gcp-bucket-soft-delete-bytes | planted-aged | 8 days: 100 GiB or more of soft-deleted objects in a bucket 7 days old | no: 100 GiB to upload |
| 60 | gcp-bucket-noncurrent-no-lifecycle | planted-aged | 8 days: 100 GiB or more of old object versions, no lifecycle rule | no: 100 GiB to upload |
| 61 | gcp-bucket-incomplete-multipart | planted-aged | 8 days: 1 GiB or more of unfinished multipart uploads in a bucket 7 days old | no |
| 62 | gcp-idle-workbench-instance | planted-aged | 16 days: a running Workbench instance nobody uses | no |
| 63 | gcp-idle-dataflow-streaming | planted-aged | 16 days: a streaming Dataflow job that processes nothing | no |
| 64 | gcp-idle-regional-lb-forwarding-rule | planted-aged | 16 days: a regional load balancer rule with no traffic | no: an unused rule may send no points at all |
| 65 | gcp-old-custom-image | planted-aged | 1 day: a custom image at least 1 day old, scanned with `-snapshot-age 1` | aged |
| 66 | gcp-unused-reservation | planted-now | a specific reservation with more VMs reserved than in use | compute |
| 67 | gcp-empty-sole-tenant-node | blocked-by-trial | the smallest node type (c2-node-60-240) has 60 cores, the trial allows 8; an n1-node-96-624 lists at $6.25/h | no |
| 68 | gcp-idle-cloudsql-sqlserver | planted-aged | 16 days: a running SQL Server instance (licence billed too) with no connections | no |
| 69 | gcp-artifact-registry-no-cleanup | other | needs 100 GiB or more of images pushed to a repository with no cleanup policy | no |
| 70 | gcp-old-machine-image | planted-aged | 1 day: a machine image at least 1 day old, scanned with `-snapshot-age 1` | aged |
| 71 | gcp-idle-data-fusion | planted-aged | 16 days: a Data Fusion instance (Developer, $0.35/h) with no pipeline runs | no: about $135 |
| 72 | gcp-idle-vector-search-endpoint | too-expensive | 16 days of a Vector Search serving node at $1.01/h | no |
| 73 | gcp-idle-memcached | planted-aged | 16 days: a Memorystore for Memcached instance with no traffic | no |
| 74 | gcp-idle-valkey | planted-aged | 16 days: a Memorystore for Valkey instance (from $0.03/h a node) with no clients | no |
| 75 | gcp-idle-redis-cluster | planted-aged | 16 days: a Memorystore Redis Cluster (from $0.03/h a node) with no clients | no |
| 76 | gcp-idle-tpu | blocked-by-trial | TPU quota starts at zero and a trial can't ask for more; $1.20/h a chip and up | no |
| 77 | gcp-idle-dataproc-metastore | planted-aged | 16 days: a Dataproc Metastore service (Developer, $0.34/h) with no queries | no: about $130 |
| 78 | gcp-hyperdisk-overprovisioned | planted-aged | 16 days: a Hyperdisk with paid-for IOPS or throughput it doesn't use, on a VM family that takes Hyperdisk (not E2) | no |
| 79 | gcp-bigquery-idle-reservation | too-expensive | 16 days of an unused slot reservation: 50 slots is the smallest step, $2.00/h at the cheapest edition | no |
| 80 | gcp-bigquery-compute-model | other | needs $50 of on-demand queries in 30 days (about 8 TiB scanned) | no |
| 81 | gcp-bigquery-storage-billing | other | needs hundreds of GiB in a dataset before the other billing model saves $5 a month | no |
| 82 | gcp-bigquery-time-travel-window | other | needs hundreds of GiB of changed table data before a shorter window saves $5 a month | no |
| 83 | gcp-log-retention | planted-aged | more than 30 days: a log bucket keeping logs past the free 30 days, with billed bytes on 2 whole days | no |
| 84 | gcp-log-ingest | planted-aged | 16 days: one log taking in about 50 GiB a month ($25) every day | no: about $25 |
| 85 | gcp-monitoring-ingest | planted-aged | 16 days: one custom metric type costing $25 a month | no: about $25 |
| 86 | gcp-recommender | other | Google decides when it recommends something: days to weeks, not ours to trigger | no |

## Not provable by any real test here

- gcp-commitment-expiring, gcp-commitment-underused: a commitment is a 12-month
  bill that can't be cancelled.
- gcp-idle-interconnect-attachment: needs a physical or partner circuit.
- gcp-empty-sole-tenant-node, gcp-idle-tpu: outside what a trial project may
  create, and far over the budget on a paid one.
- gcp-recommender: the finding comes from Google's Recommender, on its own
  schedule.
- gcp-idle-bigtable, gcp-oversized-bigtable, gcp-idle-vector-search-endpoint,
  gcp-bigquery-idle-reservation: possible on a paid project, at $230 to $770
  for the 16 days.
- gcp-artifact-registry-no-cleanup, the three BigQuery model and storage checks
  and the large-bucket checks: possible, but they need 100 GiB to 8 TiB of
  data made up and moved.

These stay covered by the unit tests and the emulated end-to-end run only.

## Open questions the first real run answers

- gcp-unused-reservation: does the API send `inUseCount` when it is 0, and is
  an e2-micro reservation allowed.
- gcp-empty-gke-regional: the check now counts nodes from the pools' instance
  groups, because the API leaves out a `currentNodeCount` of 0 and keeps
  `initialNodeCount` at 1 after a resize; the first run shows whether a pool
  resized to 0 still lists its instance groups.
- gcp-cloudsql-extended-support: can a MySQL 5.7 instance still be created
  (the priced case); the PostgreSQL 14 forecast doesn't depend on it.
- gcp-public-ipv4-in-use: does a stopped VM still show its static address
  (the group's VM has no public IP, so the running-VM case is not planted).
- The 14-day idle checks on NAT, VPN, regional load balancers and Cloud Run:
  does an unused resource send zero points or none.
