# Google Cloud setup (preview)

Every plan can run 87 Google Cloud preview checks; without a key, on one project per run. Most findings are priced; unpriced ones say why. Each finding is labelled preview; report a wrong one with its ID through the [wrong-finding form](https://github.com/ThePun1sh3R/costhound/issues/new?template=wrong-finding.yml). Without a key, a fix command that changes anything (backups included) is printed commented out behind "verify first:" unless the finding has high confidence; read-only commands stay runnable. See [what it scans](#what-it-scans).

## 1. What you need

- Application Default Credentials from your own user login: `gcloud auth application-default login`
- No key: one project per run, your own user ADC (`authorized_user`). Fix bundles, history and the savings ledger, HTML, signed and redacted reports need a key.
- A Pro or Team license key (`-license`, `$COSTHOUND_LICENSE`, or `<config dir>/costhound/license`) for more
- Pro: up to 3 slots shared across AWS account IDs, Azure subscription IDs and GCP project IDs. The key must list each project. Pro accepts only your own user ADC (`authorized_user`), not a service account.
- Team: the key must list every project (there is no org-wide GCP cover). Team can also use a service account via ADC.

## 2. Least-privilege access

Grant **Viewer** (`roles/viewer`) and **Recommender Viewer** (`roles/recommender.viewer`) on each project you will scan. Viewer includes `logging.buckets.list` (log bucket retention), `bigquery.datasets.get`, `bigquery.tables.list`, and `bigquery.tables.get` (BigQuery storage billing model), Cloud Monitoring reads for billed log retention bytes and per-log ingest volume (`logging.googleapis.com/byte_count`), and the per-project billing link (`cloudbilling.googleapis.com` projects.getBillingInfo; Project Viewer is enough). Recommender Viewer covers every project-scoped family this scan reads (Compute idle/rightsize, Cloud SQL idle and overprovisioned, custom-image idle, GKE diagnosis cost/idle, Cloud Run cost, CUD usage-commitment, Cloud Storage bucket soft-delete, unattended project utilization, BigQuery partition/cluster and capacity-commitment advice). With **Spend Based Commitment Recommender Viewer** (`roles/recommender.ucsViewer`) on the billing account, costhound also shows spend-based commitment advice (purchase advice, not counted as waste).

**Idle BigQuery reservations** (`gcp-bigquery-idle-reservation`) flags reservations older than the idle window with baseline slots and no assignments. It skips reservations whose idle slots can be borrowed by assigned reservations in the same admin project, location, and edition. Estimated savings cover pay-as-you-go baseline slots after active capacity commitments. If access is denied, grant `roles/bigquery.resourceViewer` on the reservation admin project.

**BigQuery compute model** (`gcp-bigquery-compute-model`) uses the read-only `jobs.list` API for the last 30 days of completed query jobs. Grant BigQuery Resource Viewer (`roles/bigquery.resourceViewer`, which includes `bigquery.jobs.listAll`) on each query project. The setup check probes this permission. The scan skips lists it cannot complete within 20 pages or 10,000 jobs and reports unreachable locations, incomplete statistics and missing prices as unjudged.

The check compares on-demand Analysis bytes billed with recorded slot-hours at Standard and Enterprise pay-as-you-go rates for each project and location. It excludes jobs with external-service charges and applies one monthly 1 TiB allowance across observed usage per known billing account. When the billing link is unavailable, it assigns the allowance once across that project's locations. On-demand estimates allocate a lower bound on observed list-price spend and the check skips projects below $50. It reports an Editions comparison only when the cheaper edition's consumed-slot estimate is at most half the on-demand estimate, because autoscaling minimums and rounding raise a real Editions bill.

For baseline reviews, include the reservation admin project in the scan and grant BigQuery Resource Viewer and Monitoring read access there. Cloud Monitoring reports slot utilization across projects using the reservation. The scan requires a matching reservation series with a sample for every minute of 30 full UTC days. It flags baselines at least twice the measured peak and at least 50 slots above it, nets out ACTIVE capacity commitments of the same edition in the same location, and skips when commitments cover the baseline. Fix bundles provide review guidance.

**BigQuery time-travel windows** (`gcp-bigquery-time-travel-window`) flags datasets on physical storage billing whose `maxTimeTravelHours` is above 48 while `numTimeTravelPhysicalBytes` from table storage stats is non-zero. Savings assume steady churn and price the GiB that a 2-day window would not keep at the active physical list rate. Datasets already flagged by `gcp-bigquery-storage-billing` are skipped because switching to logical billing removes time-travel charges. Fixes are review-only (`bq update --dataset=true --max_time_travel_hours=48`). The ledger observes the billing model and window hours and books when the window reaches 48 hours, the dataset is deleted, or billing switches to logical.

**Log ingest** (`gcp-log-ingest`) reads Cloud Monitoring `logging.googleapis.com/byte_count` grouped by `metric.label.log` over the same 14-day UTC window as most usage checks, scaled to a 30.4-day month. It skips _Required audit logs that are not billed, prices standard ingest from the catalog free tier and paid GiB rate, and prices VPC flow, firewall and NAT logs at the vended GiB rate. The saving is what excluding those bytes would cost at list price; the check does not judge whether the logs are used, so treat the dollars as an upper bound to review, not proven waste.

**Monitoring metric ingest** (`gcp-monitoring-ingest`) reads `monitoring.googleapis.com/billing/bytes_ingested` and `samples_ingested` grouped by `metric.label.metric_type` over the same window, scaled to a 30.4-day month. It prices chargeable Ops Agent, workload, custom, external, logs-based and Managed Prometheus metric types from the catalog tiered MiB and sample SKUs and reports up to five types whose excluding would save at least $25/month at list price. It does not judge whether those metrics are used; the dollars are an upper bound to review, not proven waste.

**Public Cloud NAT data processing** (`gcp-nat-data-processing`) requires daily sent and received bytes for all 14 full UTC days. It projects the combined GiB to a 30.4-day month and shows processing costs of at least $20/month outside the waste total. If the regional price is missing or invalid, the check shows usage with the cost unavailable at a projected volume of at least $20 divided by the $0.045/GiB public list rate (about 444.44 GiB/month). The metrics give no destination breakdown. Router inventory is covered by `roles/compute.viewer` (`compute.routers.list`) and the counters by `roles/monitoring.viewer` (`monitoring.timeSeries.list`).

**Cross-zone VM transfer cost** (`gcp-cross-zone-transfer`) reads each VM's `networking.googleapis.com/vm_flow/egress_bytes_count` and sums same-region cross-zone egress only (flows whose `remote_zone` is in the same region as the VM's own zone, excluding same-zone, empty `remote_zone`, and cross-region traffic). It projects the GiB to a 30.4-day month and estimates monthly cost at the GCP inter-zone egress list rate of $0.01/GiB (SKU `DE9E-AFBC-A15A`; or a regional catalog rate when present), showing estimates of at least $20/month outside the waste total. Confidence is low: the metric gives the peer zone, not the application. Counters are covered by `roles/monitoring.viewer` (`monitoring.timeSeries.list`).

**Cloud TPUs with idle TensorCores** (`gcp-idle-tpu`) lists TPU VM nodes by zone and checks 14 full UTC days of `tpu_worker` idle duration for READY nodes. Reserved nodes are skipped, and nodes without a covered `tpu_worker` idle metric are shown as not read. On-demand v5e, v5p and v6e estimates use the topology's chip count and the regional chip-hour rate.

**Oversized Cloud SQL** (`gcp-oversized-cloudsql`) reads Cloud Monitoring `database/cpu/utilization`, `database/memory/usage`, and (for PostgreSQL) `postgresql/num_backends_by_state` or (for MySQL, when set) `network/connections` over a 30-day UTC window. It targets Enterprise `db-custom` tiers and Enterprise Plus fixed tiers one step smaller in the same series, includes regional (HA) instances, and yields to idle Cloud SQL findings on the same instance.

**Idle Cloud SQL read replicas** (`gcp-idle-cloudsql-replica`) uses the same 14-day UTC window and CPU thresholds as idle Cloud SQL. It requires covered connection counts every day from PostgreSQL backends or MySQL connections, at or below the idle Cloud SQL bar. It skips replicas that have downstream replicas and designated cross-region failover targets. Other cross-region replicas are low confidence because they may serve disaster recovery. The estimate covers the replica's compute and storage, and the ledger verifies deletion.

**Regional HA on non-production Cloud SQL** (`gcp-cloudsql-ha-nonprod`) looks for a regional primary with an `env`, `environment`, `stage` or `tier` user label set to `dev`, `development`, `test`, `testing`, `qa`, `staging`, `stage` or `sandbox`, case-insensitively. It prices the regional-to-zonal difference for the same compute and storage. Changing availability restarts the instance. The finding includes the rollback command.

**Cloud SQL Enterprise Plus without data cache** (`gcp-cloudsql-enterprise-plus-unneeded`) looks at Enterprise Plus N2 instances with the data cache off. Every Enterprise Plus N2 tier has 8 GiB per vCPU and Enterprise allows at most 6.5, so the target is the Enterprise custom tier with the same vCPUs and the most memory Enterprise allows (an 8 vCPU / 64 GiB instance becomes `db-custom-8-53248`). It reports only when the covered memory peak stays at or below half the target memory and PostgreSQL connections fit the target's default limit, the same rules as the oversized Cloud SQL check, and prices the compute difference. Review the 99.99% SLA, near-zero-downtime maintenance and longer point-in-time recovery before changing editions. Both configuration checks yield to idle and rightsizing findings on the same instance. The ledger looks for zonal availability or the Enterprise target tier, respectively.

**Idle and oversized managed instance groups** (`gcp-idle-mig`, `gcp-oversized-mig`) judge fixed-size zonal and regional MIGs as a group: members are matched by the `created-by` metadata URL, must equal `targetSize`, and use the same idle or rightsizing rules as standalone VMs (idle still uses daily network totals; oversized compares measured egress peaks to a quarter of the candidate machine type's documented egress cap). Autoscaled, multi-version, stateful, flexible-machine-type and GKE/App Engine flexible pools are skipped; MIG members never get VM-level idle or oversized findings.

**Non-production MIG off-hours** (`gcp-mig-off-hours`) flags non-production zonal and regional MIGs idle on the same weekly schedule for four weeks. It judges each hour by the busiest member (CPU max and network), reuses the VM off-hours plan and sustained-use pricing for member vCPU and memory, and skips stateful MIGs, GPU/local-SSD/Spot templates, GKE-managed MIGs (`gke-` name prefix), MIGs already at size 0, and autoscalers that already have scaling schedules. Idle or oversized MIG findings on the same group win. Fixes are review-only: autoscaler minimum 0 plus a work-hours scaling schedule (or create that autoscaler when none exists). The ledger books like other GCP off-hours checks (`scheduled`, `stopped`, or a newly dark stretch).

**Non-production GKE node pool off-hours** (`gcp-gke-nodepool-off-hours`) flags non-production GKE Standard node pools (not Autopilot) idle on the same weekly schedule for four weeks. It judges each hour by the busiest node's GKE CPU allocatable utilization, reuses the VM off-hours plan and sustained-use pricing for node vCPU and memory, and skips the cluster's only node pool, Spot/preemptible/GPU/local-SSD pools, pools already at 0 or with autoscaling min 0, and pools with less than four weeks of data. Non-production labels may sit on the cluster or the node pool. Fixes are review-only `gcloud container clusters resize` (and autoscaling min 0 when autoscaling is on) run from Cloud Scheduler or CI. The ledger books like other GCP off-hours checks (`stopped` at size 0, or a newly dark stretch).

**Underrequested GKE node pools** (`gcp-gke-nodepool-underrequested`) cover fixed-size pools in Standard clusters with exactly one pool because Monitoring reports these metrics at cluster scope. The check uses 14 days of CPU and memory requests and targets 70% of each node's allocatable capacity. The estimate uses configured requests rather than actual usage, includes DaemonSet requests, and prices only Compute Engine nodes. Boot disks are excluded from the estimate.

**Underused GKE node pools** (`gcp-gke-nodepool-underused`) cover fixed-size pools in multi-pool Standard clusters where per-pool pod requests are not visible in Monitoring. It uses 14 days of hourly GKE node CPU allocatable utilization and non-evictable memory use, maps series to pools through managed instance group members or `baseInstanceName` prefixes, and targets 60% of allocatable capacity. Savings price removable nodes like the underrequested check. Fixes are review only. The ledger books when the pool is gone, autoscaling is on, or node count is at or below `nodes_needed`.

**Autoscaler minimum GKE node pools** (`gcp-gke-autoscaler-min-count`) cover autoscaling-on pools in the same multi-pool Standard clusters when instance-group target sizes stay at the pool minimum for the whole metrics window and hourly node metrics never show more nodes than that minimum. It uses the same 14-day utilization series and 60% headroom as the underused check, compares needed nodes to the per-zone or total minimum, and prices the gap like underused. Fixes are review only. The ledger books when the pool is gone or observed node count is at or below `nodes_needed` (not when only the configured minimum drops).

**Over-requested GKE clusters** (`gcp-gke-overrequested`) cover Standard clusters with any number of node pools. It reads the free GKE system metrics summed over the cluster in 5-minute periods (CPU and memory requests, CPU use, non-evictable memory use, node allocatable CPU and memory) and needs 90% of the window's periods. It flags a cluster whose requests fill at least 60% of the nodes on average while use stays at or under half of the requests even in the busiest 5 minutes, for CPU and memory. Requests sized to that peak, with 50% headroom for CPU and 25% for memory, need that share of today's nodes; the saving is the rest, at most half, of the node pools' on-demand bill after any `gcp-gke-nodepool-underrequested` or `gcp-spot-candidate-nonprod` saving on the same pools. It is unpriced with Spot, preemptible or GPU pools, or when the cluster's node count doesn't match its instance groups. Medium confidence needs autoscaling on every pool and one machine type, because the cluster autoscaler removes nodes by requests, not use. The evidence names the namespaces that hold the most CPU requests. Fixes are review only: vertical Pod autoscaling in recommendation mode, then lower requests in the manifests. The ledger books only when the cluster is gone.

**Spot candidates on non-production MIGs and GKE pools** (`gcp-spot-candidate-nonprod`) flags labelled non-production managed instance groups and GKE Standard node pools still on standard (on-demand) VMs. Savings are the gap between on-demand compute after Google's full-month sustained use discount and the regional Spot list rate in the price snapshot (a lower bound; Spot VMs can be reclaimed at any time). It does not read commitments or reservations. It skips idle or oversized MIG findings, underrequested node pool findings, Spot and preemptible VMs, GPU shapes, stateful MIGs, GKE-owned MIGs, and protected resources. When a cluster's only non-Spot pool is flagged, one node per zone is left unpriced for system workloads. Fixes are review-only. The ledger books when observed provisioning state becomes `spot`.

**Non-production VMs off-hours** (`gcp-vm-off-hours`) flags standalone non-production VMs idle on the same weekly schedule (nights, weekends) for at least two weeks. It reads Cloud Monitoring hour by hour (CPU utilization max and network bytes), caps candidates at 200 VMs per project, and prices vCPU and memory only. It does not list project CUDs; it leaves the finding unpriced when the VM has sole-tenant placement, reservation affinity, or a commitment resource policy. Fixes are review-only instance schedules. The ledger books when hour-by-hour reads show a newly dark stretch in the latest week, the VM is stopped, or the VM is gone.

**Non-production Cloud SQL off-hours** (`gcp-cloudsql-off-hours`) runs after the other Cloud SQL checks and flags standalone non-production PostgreSQL and MySQL instances idle on the same weekly hours for at least two weeks. It reads Cloud Monitoring hour by hour (CPU max and connection counts), caps reads at 200 instances per project, and prices vCPU and memory only. Fixes are review-only Cloud Scheduler plus Workflows jobs that PATCH activation policy. The ledger uses the same `scheduled` / `stopped` signals as the VM off-hours check.

**Public IPv4 on VMs** (`gcp-public-ipv4-in-use`) checks attached external IPv4 on running Compute Engine VMs and confirmed static IPv4 on terminated VMs. It prices each standard VM address for 730 hours using the regional catalog rate ($3.65/month in us-central1). Spot and preemptible addresses stay unpriced because their $0.0025/hour SKU is missing from the snapshot. The ledger verifies the address is no longer attached or reserved in the project. An owner should review access through Cloud NAT or a load balancer before removing an address. A static address detached from its VM bills as assigned but unused ($0.01 an hour), so the finding and its fix say to release the reservation too.

**Oversized Memorystore Redis** (`gcp-oversized-memorystore-redis`) reads `stats/memory/usage`, `stats/memory/system_memory_usage_ratio`, and `stats/evicted_keys` over a 30-day UTC window for Basic tier and Standard (HA) without read replicas. It picks the cheapest priced whole-GB size at or above need (50% headroom on data and system memory, with an 11 GiB floor on Redis 6+ instances already at 11 GiB+), skips instances that evicted keys, and yields to idle Memorystore findings on the same instance.

**Idle Memorystore for Valkey** (`gcp-idle-valkey`) reads `instance/node/clients/connected_clients` summed across nodes and `instance/commandstats/total_calls_count` by command over the idle window. Cross-region secondaries are skipped. Nodes without a covered clients series leave the instance unjudged (not read).

**Idle Memorystore for Redis Cluster** (`gcp-idle-redis-cluster`) reads `cluster/node/clients/connected_clients` summed across nodes and `cluster/commandstats/total_calls_count` by command over the idle window. Cross-region secondaries are skipped. The check requires a covered client series and estimates monthly cost from every provisioned primary and replica node.

**Oversized Filestore** (`gcp-oversized-filestore`) reads `nfs/server/used_bytes`, `snapshots_used_bytes`, and NFS ops/throughput metrics (per file share) over the same 30-day sizing window as oversized VMs. It targets shrinkable tiers (Zonal, Regional, Enterprise, High Scale SSD) with a single share and no replication replicas; Basic, Standard, Premium and fixed-IOPS custom performance are skipped. Capacity need uses daily peaks plus 30% headroom; target size respects tier step and 10 TiB band rules, and performance must stay under 50% of the instance's provisioned limits when projected onto the target. Idle Filestore wins on the same instance. The ledger books when share capacity reaches the target (smaller still books; larger does not).

**Oversized Cloud Run** (`gcp-oversized-cloudrun`) runs after idle minimum-instance findings on request-based services with one container, integer vCPU ≥ 1, and no GPU limit. It lists revisions (`run.revisions.list`), reads covered `container/billable_instance_time`, then revision-level p99 `cpu/utilizations` and `memory/utilizations` over 30 days, and prices lowering CPU and memory limits on the scaled monthly billed instance time (before account free tier and CUDs). Idle minimum-instance findings on the same service win. Fixes are review-only. The ledger books when the service is gone or its observed CPU and memory are at or below the target.

Three Batch H bucket checks read Cloud Monitoring `storage/total_bytes` on `gcs_bucket`, with metric label `type` set to `soft-deleted-object`, `noncurrent-object`, or `multipart-upload`, plus a parallel query for `storage_class = STANDARD`. They use the same three-day UTC window as the large Standard bucket check, never list objects, and price savings on STANDARD bytes only (`gcp-bucket-soft-delete-bytes`, `gcp-bucket-noncurrent-no-lifecycle`, `gcp-bucket-incomplete-multipart`). Bucket metadata comes from `storage.buckets.list` (soft delete policy and lifecycle rules). The verified-savings ledger books when the bucket is deleted, soft-delete retention is shortened (pro rata on retention seconds), or a qualifying lifecycle rule is added.

**Non-production bucket in a multi-region** (`gcp-multiregion-bucket-nonprod`) targets US, EU or Asia multi-region buckets whose labels match the same non-production keys as other GCP checks (`env`, `environment`, `stage`, `tier`, and values such as `dev`, `test`, `staging`, `sandbox`). It reads Standard `storage/total_bytes` over three UTC days and prices the gap between multi-region and regional Standard list rates on the matching continent (for example US → `us-central1`). Other storage classes, write replication charges and bucket relocation itself are not priced. Relocation needs Storage Intelligence, write-locks the bucket at the final sync, and gives up cross-region failover for zone-level redundancy. Fixes are review-only (`gcloud storage buckets relocate` with a dry run first). The ledger treats a fix like the large Standard bucket check: resolved only when the bucket disappears from a complete list or the finding is otherwise gone (relocation parks until deletion).

**Standard buckets with no object reads for 30 days** (`gcp-cold-standard-bucket`) targets regional or US/EU/Asia multi-region buckets at least 31 days old with Autoclass off and no lifecycle rule that blocks Autoclass. One project-level Monitor query each for `storage/total_bytes` (by storage class), `object_count`, `api/request_count` (30 days, by method), and `network/received_bytes_count`; any failed read silences findings for the project. Cold data is estimated from Standard bytes minus uploads in the window, minus objects under 128 KiB, minus noncurrent bytes already flagged by `gcp-bucket-noncurrent-no-lifecycle`. Savings use catalog Standard and Autoclass Nearline rates (regional target from a co-located multi-region nonprod finding when present), minus the Autoclass management fee; findings need at least $5/month. Fixes are review-only (`gcloud storage buckets update --enable-autoclass`). The ledger books when Autoclass is enabled or the bucket is deleted; clearing reads or labels parks without credit.

For your user:

```
gcloud projects add-iam-policy-binding <project-id> --member="user:<email>" --role="roles/viewer"
gcloud projects add-iam-policy-binding <project-id> --member="user:<email>" --role="roles/recommender.viewer"
gcloud auth application-default login
```

costhound looks for the login in this order: `$GOOGLE_APPLICATION_CREDENTIALS`, then `$CLOUDSDK_CONFIG/application_default_credentials.json` if you set `$CLOUDSDK_CONFIG` (a second gcloud folder), then the default gcloud folder, then the host's attached account (metadata server). With `$CLOUDSDK_CONFIG` set, costhound uses neither the default folder nor the host's attached account: if there is no login file in that folder, it stops. Each scan and `-check` says which login it uses, and the account when the file names it.

With one `-projects` value, that project is the quota project. Otherwise pass `-quota-project <project-id>` or set `$GOOGLE_CLOUD_QUOTA_PROJECT`. costhound sends it as `x-goog-user-project` on every call so Google knows which project to count the call against.

**A new project.** Google leaves the Cloud Resource Manager API off in a new project, and costhound's first call reads the project through it. Turn it on in the quota project (with one project, that is the project you scan):

```
gcloud services enable cloudresourcemanager.googleapis.com --project <quota-project-id>
```

That is the only API a scan needs to start. Another API that is off in the project you scan just means there is nothing of that kind to scan (a NOTE in `-check`). With a separate quota project, the APIs costhound reads must be on there too: `-check` and the scan name each one that is off with its own `gcloud services enable` line. Turning an API on needs `serviceusage.services.enable` (Owner, Editor or Service Usage Admin); costhound itself never turns anything on.

Team, service account via ADC (for example `$GOOGLE_APPLICATION_CREDENTIALS`, or an attached account on the host):

```
gcloud projects add-iam-policy-binding <project-id> --member="serviceAccount:<sa-email>" --role="roles/viewer"
gcloud projects add-iam-policy-binding <project-id> --member="serviceAccount:<sa-email>" --role="roles/recommender.viewer"
```

Repeat the bindings for every project you scan. With more than one project, pass `-quota-project` (or set `$GOOGLE_CLOUD_QUOTA_PROJECT`).

## 3. Check your setup

`-check` verifies read-only access on every plan, even without a license (then on one project). With a key it checks every project you pass and notes the ones the key doesn't cover; a scan with a key that covers some of them but not all stops before any read and names the ones to add.

```
costhound gcp -check -projects <project-id>
costhound gcp -check -projects <project-id> -json
```

With one project, that project is the quota project. Pass `-quota-project` or set `$GOOGLE_CLOUD_QUOTA_PROJECT` to override; with two or more projects one of those is required.

Exit 0 when access is ready, or 1 when any line is FIX. Each FIX names the role or command to run. Only a 403 asks for a role: a Google 400 (Google refused the request as invalid), 404 or redirect says no role fixes it, a 429 is a rate limit or quota, a 5xx is Google busy. A NOTE names any project your key does not cover. Composer, Vertex AI and Dataproc are probed in us-central1 first (offered there, so a 400 or 404 there is a FIX), then other UP regions (up to 8), passing over regions that don't offer the service. Each API probe gets 20 seconds.

| Status | Meaning | Example |
|---|---|---|
| OK | Ready | `OK   login: default gcloud folder` · `OK   credentials: ADC type authorized_user (your own user login)` · `OK   quota-project: my-quota` · `OK   compute on my-proj: enabled and readable` |
| NOTE | Not blocking | `NOTE storage on my-proj: Cloud Storage API is not enabled, so not scanned` · `NOTE composer on my-proj: not offered in any of the 8 UP regions tried (the scan still reads every UP region)` · `NOTE recommender on my-proj: Recommender API is not enabled on my-proj, so Google's own recommendations (gcp-recommender) aren't read — gcloud services enable recommender.googleapis.com --project my-proj` · `NOTE catalog key: $COSTHOUND_GCP_CATALOG_KEY not set (snapshot prices will be used)` |
| FIX | Must fix before a scan | `FIX  credentials: Application Default Credentials not found — gcloud auth application-default login` · `FIX  project my-proj: Cloud Resource Manager API is not enabled on my-proj — gcloud services enable cloudresourcemanager.googleapis.com --project my-proj` · `FIX  project my-proj: Google HTTP 403 — grant roles/viewer on project my-proj (or check the project ID)` · `FIX  recommender on my-proj: … — grant roles/recommender.viewer on project my-proj` · `FIX  monitoring on my-proj: Cloud Monitoring API is not enabled on my-proj, so the checks that read usage metrics (…) can't be judged — gcloud services enable monitoring.googleapis.com --project my-proj` · `FIX  quota-project: not set — set -quota-project or $GOOGLE_CLOUD_QUOTA_PROJECT` |

A service-account ADC is FIX without a Team key. Sign in as yourself with `gcloud auth application-default login`.

## 4. Run a scan

```
costhound gcp -projects <project-id>
costhound gcp -projects <project-id> -json
costhound gcp -projects <project-id> -html report.html
costhound gcp -projects <project-id> -out fixes
```

With one project, that project is the quota project. Pass `-quota-project` or set `$GOOGLE_CLOUD_QUOTA_PROJECT` to override; with two or more projects one of those is required. Separate multiple project IDs with commas. To pass every project you can see, use `-projects $(gcloud projects list --format="value(projectId)" | paste -sd, -)`.

A project costhound can't read at all (its `projects.get` fails, or its scan stops at an internal error) is not in the report, and stderr says why and what to do: `project my-proj wasn't read: Cloud Resource Manager API is not enabled on my-proj — gcloud services enable cloudresourcemanager.googleapis.com --project my-proj`. When no project could be read, costhound stops there with exit 1: no report, nothing saved. When some were read, the report covers those and starts with "Incomplete scan: a project could not be read at all", `-json` has `"incomplete": "unread-project"`, the run is not saved, and a CI gate exits 1. A `-timeout` or Ctrl-C cut keeps its own mark instead.

<details>
<summary><b>Show every Google Cloud flag</b></summary>

| Flag | Default | What it does |
|---|---|---|
| `-projects` | required | comma-separated Google Cloud project IDs |
| `-quota-project` | sole `-projects` value, else `$GOOGLE_CLOUD_QUOTA_PROJECT` | ADC quota project (required when scanning more than one project) |
| `-json` | off | print the scan or setup check as JSON |
| `-check` | off | verify access only (no findings); works on every plan, including free and no license |
| `-html` | | Pro: write the interactive HTML report to this file |
| `-slack-webhook` | | Team: post a summary to this webhook (also `$COSTHOUND_SLACK_WEBHOOK`) |
| `-fail-over` | | Team: exit with code 3 when waste is at least this many $/month |
| `-fail-on-new` | off | Team: exit with code 3 when there is new priced waste since the last run |
| `-fail-on-unowned` | | Team: exit with code 3 when waste on resources with no owner label is at least this many $/month |
| `-fail-scope` | all | Team, with `-tf-state`: the CI gates count only the waste in those state files (`terraform`) or in none of them (`outside`) |
| `-tf-state` | | Team: a Terraform/OpenTofu state file, or a folder of them, to mark what is managed in code (repeat for more) |
| `-ignore-file` | `./.costhound.yaml` | acknowledged findings (same file format as AWS; GCP finding IDs work in it); `none` turns it off |
| `-min-usd` | 0.50 | hide priced findings under this many dollars a month (the report says how many it hid, by check) |
| `-no-fix` | off | hide the fix commands |
| `-redact` | off | Pro: print a shareable copy (project IDs/numbers, resource paths and self links, names, addresses and owners become keyed tokens; fix commands are left out) |
| `-redact-full` | | Pro: with `-redact`, also save the full JSON report to a new file; the redacted copy holds its SHA-256 |
| `-redact-key` | your config folder | Pro: the key `-redact` uses, made on first use |
| `-redact-map` | | Pro: with `-redact`, also write token → original to this file |
| `-sign` | | Pro: also write the JSON report to this file, and its signature to `<file>.sig` |
| `-sign-key` | your config folder | Pro: the signing key for `-sign` (make it with `costhound keygen`) |
| `-snapshot-age` | 90 | report snapshots at least this many days old, like the AWS option |
| `-out` | | Pro: write a fix bundle to this new or empty folder |
| `-concurrency` | 4 | projects scanned at the same time |
| `-no-history` | off | don't save this run or compare it with the last one |
| `-history-dir` | | where runs are saved (default: `<config dir>/costhound/runs`) |
| `-timeout` | 10m | give up after this long; the report shows what was read, the sources it didn't reach say `unjudged (scan canceled)`, the run is not saved, and a CI gate exits 1; the text, HTML and Slack summary start with an "Incomplete scan" line and `-json` has `"incomplete": "timeout"`. Ctrl-C (or SIGTERM) during the scan does the same (`"interrupted"`) but exits 130 (143) and says so on stderr; a second Ctrl-C quits at once |
| `-license` | `$COSTHOUND_LICENSE`, then `<config dir>/costhound/license` | license key or key file |

</details>

Each complete run is compared with the last scan of the same project set, and confirmed fixes go into the verified-savings ledger. `-no-history` skips both. Owner labels use the same keys as AWS owner tags (`owner`, `team`, `created-by`, `contact`).

Spanner, Bigtable and Filestore rightsizing use a 30-day Cloud Monitoring window (same as oversized VMs): daily maxima of utilization (and for Filestore, storage bytes plus NFS ops/throughput rates), with headroom on a smaller allowed capacity. **Oversized running VMs** (`gcp-oversized-running-vm`) use that same window for CPU, memory and disk, but require covered hourly peaks of `instance/network/sent_bytes_count` (largest 60-second sample, summed across load-balanced series) at or below a quarter of the candidate type's documented egress bandwidth; ingress is not a gate. When Ops Agent memory is missing, the check can still recommend a cross-shape resize in the same series with half the vCPUs and at least the current RAM (for example `n2-standard-8` → `n2-highmem-4`); measured memory still gates the usual same-shape step down. Idle Spanner, Bigtable or Filestore findings on the same instance win over oversized in one scan. Multi-region Spanner configs are reported unpriced; Bigtable node savings use each cluster's zone region.

**Cheaper E2 family VMs** (`gcp-cheaper-family-vm`) targets running predefined N2 (`n2-standard`, `n2-highmem`, `n2-highcpu`) VMs that map to the same vCPU and memory on an E2 predefined type in the zone, prices the gap after N2's sustained use discount, and applies the same 30-day CPU and egress gates as oversized VMs before recommending a series change (stop, change type, start). It runs after idle, oversized and off-hours VM checks on the same instance. When a finding needs unpricing, it may read regional resource commitments (`compute.commitments.list`, included in `roles/compute.viewer`).

**Compute Engine resource commitments to buy** (`gcp-cud-to-buy`) pools vCPU and eligible memory by billing account, region, and commitment type. Projects without a billing account ID are evaluated individually. It counts VMs that have been running for at least 30 days and leaves out Spot, preemptible, shared-core, and sole-tenant VMs, along with VMs that already have a finding. Memory is capped at 6.5 GiB per vCPU on N1 and 8 GiB per vCPU on other supported series.

The check subtracts active commitments from all scanned projects in the pool and skips pools with a failed or partial commitment read. It uses the existing instance and machine type inventory (`compute.instances.list` and `compute.machineTypes.list` permissions via aggregated lists), `compute.commitments.aggregatedList` (the aggregated call authorized by `compute.commitments.list`), and Cloud Billing `projects.getBillingInfo`. Commitments in projects outside the scan are invisible. The estimate assumes billing-account CUD sharing, which is on by default and always on for billing accounts created on or after June 16, 2026.

Advice starts at one uncovered vCPU and $10/month of estimated one-year savings. The finding shows one- and three-year estimates and break-even usage against on-demand prices after sustained use discounts. Custom VMs use the lower predefined on-demand rate. Estimates stay outside the waste total and savings ledger. The fix plan provides purchase command text for review. A finding supersedes Google's resource commitment advice in the projects and region it covers. Spend-based and BigQuery advice still appear when available.

**Expiring Compute Engine resource commitments** (`gcp-commitment-expiring`) flags commitments with auto-renew off that end within 30 days or expired within the last 30 days. Queued commitments of the same type and region can cover an expiry across scanned projects on the same billing account, including partial amounts from multiple queued commitments. When list rates are available, the finding shows the estimated monthly increase for those vCPUs and memory at on-demand rates after the full-month sustained use discount.

**Underused Compute Engine resource commitments** (`gcp-commitment-underused`) compares active vCPU and memory commitments with at least 30 days left against eligible VMs running at scan time, pooled by billing account, region, and commitment type. It counts VMs of any age and excludes Spot, preemptible, and shared-core VMs. Custom VMs use the same memory limits as the purchase check. It flags at least 2 unused vCPUs and at least 10% unused. A failed or partial commitment read marks the pool unjudged. The monthly list-price estimate uses the three-year rate if both plans are present. VMs running at other times or in projects outside the scan can also consume the commitment.

Both checks share the purchase check's commitment read and count only machine vCPUs and memory. Commitments are billed for the full term and can't be cancelled. Findings are review-only, and estimates stay outside the waste total and savings ledger.

**Oversized AlloyDB** (`gcp-oversized-alloydb`) reads Cloud Monitoring `instance/cpu/maximum_utilization`, `instance/memory/min_available_memory` and `instance/postgres/total_connections` over that same 30-day window. It targets READY N2 highmem primaries and read pools without autoscaling one step down the 128→2 ladder, prices per vCPU and GiB × billable nodes (two for regional HA primaries, `readPoolConfig.nodeCount` for read pools), and yields to idle AlloyDB on the same instance.

```
costhound savings
costhound savings -month YYYY-MM -json -html savings.html
```

Shows verified fixes for that month across AWS, Azure and GCP history on this machine. Needs Pro or Team.

## 5. Team

```
costhound gcp … -slack-webhook https://hooks.slack.com/...
costhound gcp … -fail-over 500
costhound gcp … -fail-on-new
costhound gcp … -fail-on-unowned 200
costhound gcp … -tf-state infra/
costhound gcp … -tf-state prod.tfstate -fail-scope outside
```

`$COSTHOUND_SLACK_WEBHOOK` works instead of `-slack-webhook`. A failed Slack post warns and does not change the exit code. The CI gates exit 3. `-fail-on-new` with `-no-history` or no previous run fails nothing and prints why. Unowned waste uses resources with no owner label. Ignored findings leave the totals, the CI gates and Slack, as on AWS. See [CI setup](ci.md).

```
costhound serve
```

Local dashboard on `http://127.0.0.1:8090` over saved runs (AWS, Azure and GCP). Team only; localhost only.

## 6. Fix bundles

`-out` writes `apply.sh` and `rollback.sh` for six kinds of finding. You can pick which scripts to run in `costhound apply -from <folder>`, which lists them in plain words and asks twice. Each apply script prompts first and re-checks that the resource has the same immutable ID, expected state, reported machine type, disk type or size, and labels. The script stops if anything differs.

| Finding | apply.sh | rollback.sh | Undo |
|---|---|---|---|
| Idle running VM | stop | start the VM | reversible |
| Unattached zonal Persistent Disk (pd-standard, pd-balanced, pd-ssd) | snapshot, then delete once the snapshot of this disk is READY and the disk is still unattached with unchanged `lastAttachTimestamp` and `lastDetachTimestamp` | recreate disk from snapshot (same name, type, size, zone, labels) | restorable |
| Unused static external IPv4 (regional or global) | release | reserve a **different IP** with the same name, place and tier. Set labels with `gcloud beta compute addresses update` or print the labels to add by hand if it fails | one-way |
| Idle Cloud SQL (PostgreSQL, MySQL or SQL Server) | stop with `--activation-policy=NEVER` (storage stays billed) | start with `--activation-policy=ALWAYS` | reversible |
| Idle Dataproc cluster (no secondary workers or autoscaling) | stop (disks stay billed) | start the cluster | reversible |
| Idle Vertex AI Workbench instance | stop (boot and data disks stay billed). You can also enable Workbench's idle shutdown | start the instance | reversible |
| Oversized Cloud SQL (review only) | review only: tier change restarts the instance; patch by hand | — | review only |
| Oversized Filestore (review only) | shrink file-share capacity by hand to the target GiB the finding names (online; needs free space and lowers IOPS) | grow capacity back to the previous size by hand | review only |

Disks with a Cloud KMS or customer-supplied key need a decision (exit 4). Regional, Hyperdisk and pd-extreme disks stay review steps.

The bundle README explains each review step. Detaching a disk from a stopped VM changes the VM. Removing idle Cloud NAT takes away its subnets' outbound access.

## 7. Prices

USD list prices come from Google's Cloud Billing Catalog. A dated catalog snapshot (2026-11-28) covers all 48 Compute regions. With `$COSTHOUND_GCP_CATALOG_KEY` set, live catalog prices are used for the same SKUs. A missing catalog key appears as a NOTE in `-check`.

Monthly VM figures include Google's full-month sustained use discount where it applies (N1, M1, f1-micro, g1-small 30%; N2, N2D, C2 20%). SKUs Google doesn't sell in a region and unsupported configurations stay unpriced with the reason in the finding. Examples include machine types with bundled Local SSD, bare-metal, Z3, C4D, M2, X4 and GPU machine families, Cloud SQL legacy tiers, Cloud SQL Enterprise Plus data cache and Hyperdisk-backed Cloud SQL storage, Hyperdisk ML and storage-pool disks, multi-region Spanner, unread Cloud Run billing, Dedicated VLAN attachments under 10 Gbps, and snapshots that newer snapshots of the same disk may still need.

## 8. Privacy

costhound reads metadata and metrics from a fixed allowlist of Google API routes. It uses GET requests and a bodyless POST for Compute Engine's `nodeGroups.listNodes` read. Findings, history and the ledger stay on your machine. Outside Google Cloud, the only optional call is a Slack webhook you pass yourself. With `$COSTHOUND_GCP_CATALOG_KEY`, live catalog GETs use that key; without it, built-in snapshot prices are used offline.

## 9. Troubleshooting

| FIX | What to do |
|---|---|
| `Application Default Credentials not found` / `gcloud auth application-default login` | Run that login; a service-account ADC needs a Team key |
| `Application Default Credentials not found at … (CLOUDSDK_CONFIG is set)` / `Application Default Credentials at … (CLOUDSDK_CONFIG is set) can't be read or is not a login file` | Run `gcloud auth application-default login` with the same `$CLOUDSDK_CONFIG`, or unset it to use the default gcloud folder |
| `grant roles/viewer on project …` | Bind Viewer on the project (a real refusal: an API that is off gets the line below instead). Google also answers this way for a project ID that doesn't exist or that your login can't see: check it with `gcloud projects list` |
| `… API is not enabled on …` / `gcloud services enable <api> --project …` | Run that command (Owner, Editor or Service Usage Admin on that project), then `-check` again. On a new project this is usually the Cloud Resource Manager API |
| `Google API denied` / `gcloud services list --enabled --project …` | Google said an API is off in a project costhound can't name (not the one you scan, not the quota project). Compare the enabled APIs on the scanned and quota projects, enable the missing one, then `-check` again |
| `your login can't bill API calls to the quota project …` | Grant `roles/serviceusage.serviceUsageConsumer` on the quota project, or pass another one with `-quota-project` |
| `project … wasn't read` / `nothing was scanned` | The line says why and what to do; fix it and scan again, or drop that project from `-projects` |
| `grant roles/recommender.viewer on project …` | Bind Recommender Viewer on the project |
| `quota-project: not set` / `-quota-project is required` | Pass `-quota-project` (a project you can bill API quota to, usually the one you scan) or set `$GOOGLE_CLOUD_QUOTA_PROJECT` |
| `-projects requires …` | Find project IDs with `gcloud projects list` |
| `credentials … (not allowed…)` / service accounts need Team | Upgrade, or switch to `gcloud auth application-default login` |
| `project is not ACTIVE` | Use an ACTIVE project ID |
| API NOTE, not FIX | An API costhound lists resources with (Compute, Cloud SQL, Cloud Storage, …) is not enabled in the project you scan, so costhound doesn't scan it. That isn't proof there is nothing: resources made before the API was turned off can still exist and bill; turn it on and scan again to see them. The scan lists these on stderr (`my-proj: … aren't enabled, so not scanned`) and its text report says `not scanned (API not enabled)`. Off in a separate quota project is a FIX with its `gcloud services enable` line. Cloud Monitoring is different: it holds the usage evidence about resources that are there, so off in the project you scan is a FIX with the enable line, and the scan marks the checks that read metrics unjudged. Recommender and Cloud Billing only add to the report: off in the project you scan is a NOTE with the enable line, and the scan shows a skipped row (no gcp-recommender rows, or commitment advice without the billing account) and stays complete. The Composer, Vertex AI (aiplatform) and Dataproc rows find their regions through Compute Engine's regions.list; with Compute Engine off, costhound lists them in every region of its built-in list instead (the Compute regions of its dated price snapshot), so those rows report their own API, and a region newer than that snapshot isn't read until Compute Engine is on. If regions.list fails another way (a refusal, or Compute off in a separate quota project), those rows show that Compute error |

## What it scans

<details>
<summary><b>Show the 87 Google Cloud checks</b></summary>

| Check | What it finds |
|---|---|
| Unattached Persistent Disks | READY disks with no users, unattached for 7+ days, billed for capacity until deleted; Kubernetes PersistentVolume disks (CSI description, goog-gke-volume / kubernetes.io labels, or pvc-<uuid> name) are medium confidence, unpriced while a GKE cluster exists in the project or the cluster list could not be read in full, and priced when the project has no GKE cluster left |
| Disks kept on stopped VMs | Persistent Disks still attached to a TERMINATED VM |
| Unused static public IPv4 | RESERVED static external IPv4 addresses with no users |
| Public IPv4 on VMs | Attached external IPv4 on running VMs and confirmed static IPv4 on stopped VMs. Spot and preemptible findings are unpriced. A static address must also be released for the saving, since a detached one bills more. |
| Idle running VMs | Running VMs with covered low CPU, network and disk ops, including predefined and custom types with catalog rates (MIG members are judged as a group, not individually) |
| Non-production VMs idle at the same hours every week | Non-production standalone VMs idle on a repeating weekly schedule (nights and weekends); saving priced on vCPU and memory only unless the VM has sole-tenant placement, reservation affinity, or a commitment resource policy |
| Non-production Cloud SQL instances idle at the same hours every week | Non-production PostgreSQL and MySQL primaries idle on a repeating weekly schedule; saving priced on vCPU and memory only (storage and IP keep billing) |
| Oversized running VMs | Running VMs whose peaks fit a smaller size of the same series and shape listed in their zone, with measured egress under a quarter of that type's documented bandwidth cap (standalone VMs only; MIG members are covered by the MIG checks) |
| Cheaper E2 family VMs | Running predefined N2 VMs whose same vCPU and memory E2 type costs at least $10 and 5% less after N2's sustained use discount, with CPU and egress peaks that fit E2 limits (standalone VMs only) |
| Compute Engine resource commitments to buy | The steady floor of eligible VMs across scanned projects on a billing account, after subtracting active commitments. Shows one- and three-year savings and break-even usage as purchase advice outside the waste total. |
| Expiring Compute Engine resource commitments | Commitments without auto-renew that end in the next 30 days or ended in the last 30 days, after checking for replacement capacity. Shows the estimated on-demand price increase when rates are available. |
| Underused Compute Engine resource commitments | Compares commitments with at least 30 days left against eligible running VMs in the scanned projects. Flags at least 2 unused vCPUs and at least 10% unused. Estimated cost stays outside the waste total. |
| Idle managed instance groups | Fixed-size managed instance groups whose every member is idle by the same VM metrics; resize to zero |
| Managed instance group one size too big | Fixed-size MIGs whose every member fits the next-smaller machine type in the zone, including the same egress cap rule as oversized VMs; roll out a smaller template |
| Non-production managed instance groups idle at the same hours every week | Non-production zonal and regional MIGs whose members are idle on a repeating weekly schedule. Savings cover member vCPU and memory. Disks keep billing. |
| Idle pd-ssd that fit pd-balanced | pd-ssd disks on running VMs whose covered IOPS/throughput fit pd-balanced limits |
| Idle Public NAT gateways | Public NATs with no attributable subnets, or with covered zero NAT bytes |
| Public Cloud NAT data processing cost | Gateways with at least $20/month in data processing, shown outside the waste total. With no valid regional rate, the check applies the equivalent volume threshold at the public list rate. |
| Cross-zone VM transfer cost | VMs with same-region cross-zone egress estimated at the GCP inter-zone egress list rate ($0.01/GiB), showing at least $20/month outside the waste total (low confidence: the metric gives the peer zone, not the application). |
| Idle HTTP(S) forwarding rules | Global external HTTP(S) forwarding rules with empty backends or covered zero requests |
| Idle Classic VPN tunnels | ESTABLISHED Classic VPN tunnels with covered zero traffic |
| Idle Cloud SQL PostgreSQL | Running Enterprise Cloud SQL PostgreSQL with covered low CPU and near-zero backends |
| Oversized Cloud SQL | Running Enterprise Cloud SQL MySQL or PostgreSQL (including HA) whose covered peaks fit a smaller dedicated-core tier in the same series |
| Idle Cloud SQL read replicas | Running MySQL and PostgreSQL replicas with covered low CPU and no client connections (the same bar as idle Cloud SQL). Cascading replicas and designated cross-region failover targets are skipped. |
| Regional HA on non-production Cloud SQL | Running regional primaries with a non-production user label. Prices the difference in compute and storage between regional and zonal. |
| Cloud SQL Enterprise Plus without data cache | Enterprise Plus N2 tiers with the data cache off, priced against the Enterprise custom tier with the same vCPUs and up to 6.5 GiB per vCPU, only when measured memory and connections fit that smaller memory. |
| Stopped Cloud SQL storage | Stopped Cloud SQL PostgreSQL instances that still bill configured storage |
| Cloud SQL in extended support | Running Cloud SQL MySQL and PostgreSQL on a major version past standard support, billed per vCPU-hour until upgraded; versions that enter it within 180 days are a forecast |
| Idle Memorystore Redis | Basic Memorystore Redis with covered near-zero clients and no workload commands |
| Oversized Memorystore Redis | Basic and Standard (HA, read replicas off) Memorystore Redis whose covered memory peaks fit a smaller whole-GB size |
| Idle Filestore | Filestore instances with covered zero NFS activity |
| Oversized Filestore instances | Zonal, Regional, Enterprise and High Scale SSD Filestore with covered peaks that fit a smaller shrinkable capacity (snapshots and performance headroom included) |
| Idle Cloud Run minimum instances | Cloud Run services with a service-level minimum and covered zero requests |
| Oversized Cloud Run services | Request-based Cloud Run services whose CPU and memory limits sit well above 30-day utilization peaks on billed instance time |
| Empty regional GKE Standard clusters | Regional GKE Standard clusters with zero nodes and no autoscaling growth |
| GKE node pool without autoscaling whose pods request far less than its nodes offer | Single-pool Standard clusters where pod requests fit on fewer nodes at 70% of allocatable CPU and memory |
| Fixed-size GKE node pools in multi-pool clusters whose nodes use a small part of their CPU and memory | Multi-pool Standard clusters where node CPU and non-evictable memory use fit on fewer fixed-size nodes at 60% headroom |
| Autoscaled GKE node pools at their minimum whose nodes use a small part of their CPU and memory | Multi-pool Standard clusters whose autoscaled pools sat at their minimum while hourly node use fits a lower minimum at 60% headroom |
| Non-production GKE Standard node pools idle at the same hours every week | Labelled non-production pools in multi-pool Standard clusters that are idle on a weekly schedule for four weeks. Savings use the vCPU and memory cost of stopped node-hours. |
| GKE Standard clusters whose nodes are held by requests pods do not use | Standard clusters whose pod requests fill at least 60% of the nodes while use stays at half of the requests or less, even in the busiest 5 minutes: priced as the share of the node bill that requests sized to use would free, after the node-pool and Spot findings on the same pools |
| Non-production MIGs and GKE node pools that may fit Spot | Managed instance groups and GKE node pools labelled non-production that still run standard VMs, priced at the Spot gap from the catalog snapshot; does not read commitments or reservations; groups labelled protect, keep, do-not-delete, standby or replica are skipped |
| GKE clusters in extended support | Extended release channel clusters on a minor version past standard support, billed the extended period cluster management fee until upgraded; minors that leave standard support within 180 days are a forecast |
| Idle Cloud Composer 2 environments | Running Composer 2 environments with covered zero DAG and task runs |
| Idle Vertex AI endpoints | Endpoints with dedicated replicas and covered zero predictions |
| Idle Spanner instances | Provisioned Spanner with covered near-zero CPU and no API requests |
| Oversized Spanner instances | Provisioned READY Spanner (no autoscaling) whose covered CPU and storage peaks fit a smaller allowed processing-unit size |
| Idle AlloyDB primaries | Running AlloyDB primaries with covered low CPU and near-zero backends |
| Oversized AlloyDB instances | READY AlloyDB primaries and read pools (no autoscaling) on default N2 highmem whose covered CPU, memory and connection peaks fit one vCPU step smaller |
| Idle Bigtable instances | PRODUCTION Bigtable with serve nodes and covered zero server requests |
| Oversized Bigtable clusters | PRODUCTION Bigtable clusters (no autoscaling) whose covered CPU and storage peaks fit fewer serve nodes; priced per cluster region |
| Idle Dataproc clusters | RUNNING Dataproc clusters with covered zero jobs |
| Old disk snapshots | READY Compute Engine snapshots older than `-snapshot-age` days (default 90) that no snapshot schedule made; priced only when no newer snapshot of the same disk exists, because snapshots are incremental |
| Idle Cloud SQL MySQL | Running Enterprise Cloud SQL for MySQL with covered low CPU and near-zero connections |
| Idle Memorystore Redis Standard | Standard (HA) Memorystore Redis without read replicas, with covered near-zero clients and no client commands on the primary |
| Idle HA VPN tunnels | ESTABLISHED HA VPN tunnels with covered zero traffic, reported only when every tunnel on the gateway is idle |
| Idle Interconnect VLAN attachments | ACTIVE Dedicated and Partner VLAN attachments with covered zero traffic, reported only when every attachment on the same network in that region is idle |
| Large Standard buckets without lifecycle | Buckets with at least 1 TiB in Standard storage, Autoclass off and no lifecycle rule that deletes objects or changes their class; cost only (the monthly cost is shown, no saving is counted) |
| Standard buckets with no object reads for 30 days | Regional or multi-region Standard buckets at least 31 days old, Autoclass off, with no reads in 30 days; prices Autoclass Nearline savings minus the management fee; review-only enable Autoclass |
| Non-production bucket in a multi-region | US, EU or Asia multi-region buckets with non-production labels and Standard bytes in Monitor; priced as the regional Standard list-price gap; review-only relocate fix |
| Cloud Storage soft-deleted object bytes | Buckets at least 7 days old with soft delete enabled and at least 100 GiB in soft-deleted bytes (Monitor `storage/total_bytes`, type `soft-deleted-object`); saving priced on STANDARD GiB at the list rate |
| Cloud Storage noncurrent versions without expiry | At least 100 GiB in noncurrent object bytes and no bucket-wide lifecycle Delete rule that expires noncurrent versions (versioning may be off with old versions left); STANDARD bytes priced at the list rate |
| Cloud Storage incomplete multipart uploads | At least 1 GiB in unfinished multipart upload bytes with no bucket-wide AbortIncompleteMultipartUpload rule; STANDARD bytes priced at the list rate |
| BigQuery datasets on the more expensive storage billing model | Datasets billed on logical bytes where physical would be cheaper (or the reverse when time-travel volume dominates), from table storage stats and catalog logical vs physical GiB-month rates; US/EU multi-region and regional locations; first 10 GiB/mo per storage type not deducted |
| BigQuery time-travel windows longer than needed on physical billing | Physical-billing datasets with more than 2 days of time travel and billable time-travel physical bytes; saving priced by shortening `maxTimeTravelHours` to 48 at the active physical GiB-month rate; skips datasets the storage-billing check already flagged |
| BigQuery reservation paying for baseline slots no project uses | Older reservations with paid baseline slots, no assignments or idle-slot sharing, and pay-as-you-go savings after active commitments |
| BigQuery query compute model and oversized reservation baselines | 30 days of query bytes and slot-hours at catalog rates, plus baseline slots relative to the busiest hour for directly assigned reservations; projects over the job-list cap (10k jobs / 20 pages) come out unjudged |
| Log buckets kept longer than the free 30 days | User-defined Cloud Logging buckets (not _Required) with retention over 30 days, unlocked, and charged bytes_stored past the default window; priced from the catalog GiB-month rate × retained volume |
| Logs that cost the most to ingest into Cloud Logging | Per-project `logging.googleapis.com/byte_count` by log ID over the metric window; up to five logs whose cutting would save at least $25/month at list price after the project free ingest tier (vended VPC/firewall/NAT logs at the vended rate) |
| Metric types that ingest the most chargeable data into Cloud Monitoring | Per-project `monitoring.googleapis.com/billing/bytes_ingested` and `samples_ingested` by `metric.label.metric_type` over the metric window; up to five chargeable types whose excluding would save at least $25/month at tiered Monitoring list price (Ops Agent, custom, logs-based, and Managed Prometheus metrics) |
| Idle Vertex AI Workbench instances | ACTIVE Workbench (notebooks v2) instances whose underlying Compute Engine VM shows covered low CPU; priced as VM compute plus the Workbench management fee (e2/n1/n2/n2d); CPU idle is an approximation of Workbench's kernel-activity shutdown |
| Idle Dataflow streaming jobs | RUNNING STREAMING jobs with covered zero throughput; priced from current worker vCPU, memory and disk (Streaming Engine units not priced) |
| Idle regional LB forwarding rules | Regional external Application LB and regional proxy Network LB forwarding rules with covered zero traffic; unpriced (docs do not say how regional rules bill) |
| Old custom images | READY project custom images older than `-snapshot-age` (default 90 days); low confidence because no API says whether a template or MIG still uses the image |
| Unused Compute Engine reservations | READY single-project specific reservations with fewer VMs in use than reserved; skips commitment-attached, auto-deleting, shared, managed-service, placement and future-reservation ones; priced as the unused VMs' vCPU and memory (e2/n1/n2/n2d; GPUs, local SSDs and other families unpriced); review only, released capacity may not come back |
| Empty sole-tenant nodes | Nodes with no VMs in READY sole-tenant node groups, minus the holdback `MIGRATE_WITHIN_NODE_GROUP` needs; skips groups whose autoscaler keeps them as its minimum; priced as node vCPU and memory plus the sole-tenancy premium |
| Idle Cloud SQL SQL Server | Like Idle Cloud SQL MySQL, for SQL Server instances; priced as compute plus the SQL Server license for 2017, 2019, 2022 and 2025 (Express free); other versions, 2017 Standard on 4 or fewer vCPUs and 2025 Web show compute only |
| Large Artifact Registry repositories without cleanup | Standard repositories of at least 100 GiB with no cleanup policy, or policies only in dry run; cost only: shows the monthly storage cost (free tier not deducted), not a saving |
| Old machine images | READY machine images older than `-snapshot-age`; low confidence and report only, since machine images are deliberate VM backups; multi-region storage unpriced |
| Idle Cloud Data Fusion instances | ACTIVE instances older than the metric window with a liveness series and no pipeline runs; low confidence (v2 metrics may be opt-in); priced at the edition hourly rate × 730, Basic minus its 120 free hours a month |
| Idle Vector Search deployed indexes | Deployed indexes (not the storage tier) with replicas reporting and covered zero queries; priced as shards × replicas × the serving machine's node-hour rate; automatic resources unpriced |
| Idle Memorystore for Memcached | READY instances whose nodes report uptime but served no operations; unpriced (catalog has M1 and M2 rates; Google does not document which applies) |
| Idle Memorystore for Valkey | ACTIVE instances older than the metric window with covered near-zero client connections on every node and no data commands; cross-region secondaries skipped; priced as provisioned shards × (1 + replicas) × the regional node-hour rate |
| Idle Memorystore for Redis Cluster | ACTIVE clusters older than the metric window with covered near-zero client connections and no data commands. Cross-region secondaries are skipped. Pricing uses shards × (1 + replicas per shard) × the regional node-hour rate |
| Cloud TPUs with idle TensorCores | READY, non-reserved nodes with covered idle TensorCores over 14 days. On-demand v5e, v5p and v6e are priced by topology chip count and the regional chip-hour rate |
| Idle Dataproc Metastore services | ACTIVE services reporting health with no requests; flagged even with deletion protection on (the fix says to honor it); priced by tier, Metastore 2 by scaling factor |
| Over-provisioned Hyperdisk performance | One finding per over-provisioned dimension (IOPS, throughput) on Hyperdisk Extreme, Throughput, Balanced and Balanced HA disks on one running VM; targets keep Google's per-size minimums, Balanced IOPS/throughput coupling, 30% headroom and Balanced's free baseline, and need a 20% saving; storage-pool and ML disks skipped |
| GCP Recommender cost recommendations nothing else covers (idle SQL/image/reservation/GKE, Run, CUD purchase advice, bucket soft-delete) | Recommender rows nothing else covers; priced from Recommender when USD savings are clear; CUD purchase advice is kind `commitment` and never in the waste total |

</details>

GCP Recommender ACTIVE recommendations are read too: idle VM/disk/address and machine-type, Cloud SQL idle and overprovisioned, idle custom images, GKE diagnosis cost/idle-cluster, idle and underused reservations, Cloud Run cost, MIG machine-type, CUD usage-commitment (kind `commitment`, never in the waste total), and Cloud Storage bucket soft-delete. When one matches a costhound finding on the same resource, costhound's finding wins and shows Recommender's advice; otherwise they appear as `gcp-recommender` findings priced from Recommender's own `costProjection` when USD savings and duration are unambiguous (never booked as fixes). `gcp-cud-to-buy` supersedes Compute Engine usage commitment recommendations in each project and region it covers.
