# Azure setup (preview)

Every plan can run 112 Azure preview checks, including the Azure Advisor check; without a key, on one subscription per run. Most findings are priced; unpriced ones say why. Each finding is labelled preview; report a wrong one with its ID through the [wrong-finding form](https://github.com/ThePun1sh3R/costhound/issues/new?template=wrong-finding.yml). Without a key, a fix command that changes anything (backups included) is printed commented out behind "verify first:" unless the finding has high confidence; read-only commands stay runnable. See [what it scans](#what-it-scans).

## 1. What you need

- The Azure CLI, signed in: `az login`
- No key: one subscription per run, `-auth cli` with your own interactive `az login`. Fix bundles, history and the savings ledger, HTML, signed and redacted reports need a key.
- A Pro or Team license key (`-license`, `$COSTHOUND_LICENSE`, or `<config dir>/costhound/license`) for more
- Pro: up to 3 slots shared across AWS account IDs, Azure subscription IDs and GCP project IDs. The key must list each subscription. Scans use `-auth cli` (your own interactive `az login` only).
- Team: listed subscriptions, or a whole Entra tenant on the key. Service-principal scans need Team.

## 2. Least-privilege access

Grant the built-in **Reader** role on each subscription you will scan. Owner and Contributor include Reader access. costhound reads resource metadata and metrics through allowlisted Azure Resource Manager GET routes. It also sends a fixed, read-only Cost Management Query POST on each scanned subscription.

The reads outside ARM are two fixed queries on `api.loganalytics.azure.com`: each workspace's Usage table (how many GB each table took per day, no log content), and, for `azure-aks-overrequested`, a Container insights aggregate that returns only per-pool numbers (no pod, container, node or namespace names). Reader includes them (`Microsoft.OperationalInsights/workspaces/query/read`). A workspace whose data access mode needs a data role, or a query that fails, is reported as not read.

For your user (after `az login`):

```
az role assignment create --assignee <your-object-id-or-upn> --role Reader --scope /subscriptions/<sub-guid>
```

Reservation and savings-plan purchase advice (`azure-reservation-to-buy`, `azure-savings-plan-to-buy`) call Cost Management reads on each subscription (`Microsoft.Consumption/reservationRecommendations/read`, `Microsoft.CostManagement/benefitRecommendations/read`). Grant **Cost Management Reader** on the subscription when Reader alone returns empty or forbidden on those paths.

`azure-data-transfer-spend` sends one fixed Cost Management query (`Microsoft.CostManagement/query/read`). Reader usually covers it. If the query returns forbidden, grant **Cost Management Reader** on the subscription. On Enterprise Agreement accounts, turn on **AO view charges**.

For `azure-databricks-always-on-cluster`, **Reader** on the subscription covers the workspace list (`Microsoft.Databricks/workspaces/read`). The managed resource group inherits that role for VM inventory and Azure Monitor metrics (`Microsoft.Compute/virtualMachines/read` and `Microsoft.Insights/metrics/read`). The check uses ARM credentials only.

Team, unattended service principal (secret in `$AZURE_CLIENT_SECRET`, never on the command line):

```
az ad sp create-for-rbac --name <app-name> --role Reader --scopes /subscriptions/<sub-guid>
```

Use the returned `appId` as `-client-id`. Repeat `--scopes` (or further `az role assignment create`) for every subscription you scan.

Reservations and savings plans are tenant-wide commitments. Subscription Reader usually does not list them. To judge underused reservations and savings plans, also assign **Reservations Reader** and **Savings plan Reader** at tenant scope (or broader). An empty list from a scan without those roles is not proof there are none.

## 3. Check your setup

After `az login`, find your tenant and subscription IDs.

```
az account show --query "{tenant:tenantId, subscription:id}" -o table
```

`-check` verifies read-only access on every plan, even without a license (then on one subscription). With a key it checks every subscription you pass and notes the ones the key doesn't cover; a scan with a key that covers some of them but not all stops before any read and names the ones to add.

```
costhound azure -check -tenant <tenant-guid> -subscriptions <sub-guid>[,…]
costhound azure -check -tenant <tenant-guid> -subscriptions <sub-guid> -json
```

`-auth` defaults to `cli`. Pass `-auth service-principal` with `-client-id` for a service principal.

Exit 0 when access is ready, or 1 when any line is FIX. Each FIX names the role or command to run. A NOTE names any subscription your key does not cover.

| Status | Meaning | Example |
|---|---|---|
| OK | Ready | `OK   credentials: mode cli (your own az login)` · `OK   subscription <guid>: readable` · `OK   Retail Prices API: reachable` |
| NOTE | Not blocking | `NOTE Microsoft.Sql on <guid>: provider not registered (nothing to scan there)` |
| FIX | Must fix before a scan | `FIX  subscription <guid>: … — grant Reader on subscription <guid>` · `FIX  credentials: az isn't signed in to tenant <guid>, or the sign-in expired — run az login --tenant <guid>, then run costhound again` · `FIX  Retail Prices API: unreachable — allow HTTPS to prices.azure.com` |

A service-principal or managed-identity token (even via `-auth cli`) is FIX without a Team key: sign in as yourself with `az login --tenant <guid>`. Service-principal mode itself needs Team.

## 4. Run a scan

```
costhound azure -tenant <tenant-guid> -subscriptions <sub-guid>[,…]
costhound azure -tenant <tenant-guid> -subscriptions <sub-guid> -json
costhound azure -tenant <tenant-guid> -subscriptions <sub-guid> -html report.html
costhound azure -tenant <tenant-guid> -subscriptions <sub-guid> -out fixes
```

`-auth` defaults to `cli`. Pass `-auth service-principal` with `-client-id` for a service principal. Separate multiple subscription IDs with commas. To pass every subscription you can see, use `-subscriptions $(az account list --query "[].id" -o tsv | paste -sd, -)`.

<details>
<summary><b>Show every Azure flag</b></summary>

| Flag | Default | What it does |
|---|---|---|
| `-auth` | `cli` | credential mode (`cli` or `service-principal`) |
| `-tenant` | required | Microsoft Entra tenant ID |
| `-subscriptions` | required | comma-separated Azure subscription IDs |
| `-client-id` | | service-principal application ID (pass its secret via `$AZURE_CLIENT_SECRET`) |
| `-json` | off | print the scan or setup check as JSON |
| `-check` | off | verify access only (no findings); works on every plan, including free and no license |
| `-html` | | Pro: write the interactive HTML report to this file |
| `-slack-webhook` | | Team: post a summary to this webhook (also `$COSTHOUND_SLACK_WEBHOOK`) |
| `-fail-over` | | Team: exit with code 3 when waste is at least this many $/month |
| `-fail-on-new` | off | Team: exit with code 3 when there is new priced waste since the last run |
| `-fail-on-unowned` | | Team: exit with code 3 when waste on resources with no owner tag is at least this many $/month |
| `-fail-scope` | all | Team, with `-tf-state`: the CI gates count only the waste in those state files (`terraform`) or in none of them (`outside`) |
| `-tf-state` | | Team: a Terraform/OpenTofu state file, or a folder of them, to mark what is managed in code (repeat for more) |
| `-ignore-file` | `./.costhound.yaml` | acknowledged findings (same file format as AWS; Azure finding IDs work in it); `none` turns it off |
| `-min-usd` | 0.50 | hide priced findings under this many dollars a month (the report says how many it hid, by check) |
| `-no-fix` | off | hide the fix commands |
| `-redact` | off | Pro: print a shareable copy (tenant, subscription, resource group, ARM IDs, names, addresses and owners become keyed tokens; fix commands are left out) |
| `-redact-full` | | Pro: with `-redact`, also save the full JSON report to a new file; the redacted copy holds its SHA-256 |
| `-redact-key` | your config folder | Pro: the key `-redact` uses, made on first use |
| `-redact-map` | | Pro: with `-redact`, also write token → original to this file |
| `-sign` | | Pro: also write the JSON report to this file, and its signature to `<file>.sig` |
| `-sign-key` | your config folder | Pro: the signing key for `-sign` (make it with `costhound keygen`) |
| `-snapshot-age` | 90 | report managed-disk snapshots older than this many days (must be at least 1) |
| `-out` | | Pro: write a fix bundle to this new or empty folder |
| `-concurrency` | 4 | subscriptions scanned at the same time |
| `-no-history` | off | don't save this run or compare it with the last one |
| `-history-dir` | | where runs are saved (default: `<config dir>/costhound/runs`) |
| `-timeout` | 10m | give up after this long; the report shows what was read, the sources it didn't reach say `unjudged (scan canceled)`, the run is not saved, and a CI gate exits 1; the text, HTML and Slack summary start with an "Incomplete scan" line and `-json` has `"incomplete": "timeout"`. Ctrl-C (or SIGTERM) during the scan does the same (`"interrupted"`) but exits 130 (143) and says so on stderr; a second Ctrl-C quits at once |
| `-license` | `$COSTHOUND_LICENSE`, then `<config dir>/costhound/license` | license key or key file |

</details>

Each complete run is compared with the last scan of the same subscription set. The verified-savings ledger records each confirmed fix once and shows what it has saved so far. `-no-history` skips both.

```
costhound savings
costhound savings -month YYYY-MM -json -html savings.html
```

Shows verified fixes for that month across AWS, Azure and GCP history on this machine. Needs Pro or Team.

## 5. Team

```
costhound azure -auth service-principal -tenant <tenant-guid> -subscriptions <sub-guid> -client-id <app-guid>
costhound azure … -slack-webhook https://hooks.slack.com/...
costhound azure … -fail-over 500
costhound azure … -fail-on-new
costhound azure … -fail-on-unowned 200
costhound azure … -tf-state infra/
costhound azure … -tf-state prod.tfstate -fail-scope terraform
```

`$COSTHOUND_SLACK_WEBHOOK` works instead of `-slack-webhook`. A failed Slack post warns and does not change the exit code. The CI gates exit 3. `-fail-on-new` with `-no-history` or no previous run fails nothing and prints why. Ignored findings leave the totals, the CI gates and Slack, as on AWS. See [CI setup](ci.md).

```
costhound serve
```

Local dashboard on `http://127.0.0.1:8090` over saved runs (AWS, Azure and GCP). Team only; localhost only.

## 6. Fix bundles

`-out` writes `apply.sh` and `rollback.sh` for ten kinds of finding. You can pick which scripts to run in `costhound apply -from <folder>`, which lists them in plain words and asks twice. Each apply script prompts first and re-checks that the resource exists and still has the expected state, size or SKU, and tags. The script stops if anything differs.

| Finding | apply.sh | rollback.sh | Undo |
|---|---|---|---|
| Stopped-but-allocated VM | deallocate | start the VM | reversible |
| Unattached managed disk | check `uniqueId`, take an incremental snapshot, then delete once the snapshot succeeds and `lastOwnershipUpdateTime` and `Unattached` are unchanged | recreate disk from snapshot (same name, SKU, size, zone, tags) | restorable |
| Unused Standard public IP | delete | new Standard static IP, same name/zones/tags, **different address** | one-way |
| Empty App Service plan (Linux or Windows) | delete | recreate empty plan (same SKU, workers, OS, tags), passing `--is-linux true` or `--is-linux false` and verifying `properties.reserved` | restorable |
| Empty Functions Premium plan (EP1–EP3) | delete | recreate empty plan (same SKU, minimum instances, OS, tags) | restorable |
| Idle PostgreSQL/MySQL flexible server (not a replica, HA off) | stop (compute savings end when Azure restarts it after seven days; storage stays billed) | start the server | reversible |
| Idle Synapse dedicated SQL pool (workspace or standalone DataWarehouse) | pause | resume (storage stays billed while paused) | reversible |
| Idle Container Instances group | stop and deallocate (data outside mounted storage is lost) | start (public IP may change) | reversible |
| Idle Consumption Container App with minimum replicas | set minimum replicas to zero | restore the scanned minimum | reversible |
| Unused Azure Hybrid Benefit (Windows VM, Uniform scale set, SQL VM, provisioned vCore single database or elastic pool, or SQL Managed Instance) | re-check the billing flag and apply the benefit (eligible licenses required); for databases, pools and managed instances set `BasePrice` | restore the PAYG flag (`LicenseIncluded` for databases, pools and managed instances) | reversible |
| Idle Azure OpenAI provisioned deployment (review only, not one of the ten) | print recreation settings and a commented delete command | — | review only |

Disks with a customer-managed key, Azure Disk Encryption, Trusted Launch or confidential VM security type, or private-link-only access need a decision (exit 4). Ultra Disk, Premium SSD v2 and shared disks (`maxShares > 1`) stay review steps.

The bundle README explains each review step. Detaching a disk from a deallocated VM changes the VM. An empty load balancer's frontends, probes and rules cannot all be restored. Removing an idle NAT gateway changes its subnets, and rebuilding it requires its public IPs to still be available.

Oversized provisioned Gen5 vCore SQL database findings are also review-only: online scale-down can drop connections at the switch, and Business Critical read scale-out load is not in the primary metrics.

`azure-oversized-sql-elastic-pool` targets General Purpose or Business Critical Gen5 elastic pools (not DTU or Hyperscale) with a complete database list. It prices the vCore step down first and reads pool-level Monitor peaks over the same sizing window as single-database vCore rightsizing. Pool CPU, memory, workers, data IO and log rate must stay under the 50% cap after scaling to the smaller size using Microsoft's per-pool limits; allocated storage and configured max size must fit the target. Empty or idle pool findings take precedence. Savings use the SQL vCore compute and licence meters. The fix is review-only; the ledger verifies deletion or vCores at or below the target.
`azure-sql-business-critical-unneeded` targets provisioned Business Critical Gen5 single databases (not pooled, not geo-secondaries) with a full sizing window of metrics. It prices Business Critical compute and licence against General Purpose at the same vCores (zone-redundant General Purpose adds the zone-redundancy meter). Peaks must show no In-Memory OLTP use and IO and log rates that fit General Purpose limits when scaled; storage savings are excluded from the price. The fix is review-only; the ledger books when the database is deleted or its observed SKU is General Purpose.

`azure-sql-serverless-candidate` targets provisioned General Purpose Gen5 single databases (not elastic pools, not Azure Hybrid Benefit, not zone-redundant) with at least four weeks of hourly Monitor metrics showing stretches long enough for serverless auto-pause. It prices provisioned compute against serverless at the full vCores for active hours only (the real serverless bill is usually lower). Auto-pause blockers such as geo-replication, failover groups, long-term backup retention, DNS aliases, elastic jobs and SQL Data Sync are read per database. The fix is review-only; the ledger books when the database is deleted or its SKU becomes serverless.

`azure-sql-databases-to-elastic-pool` groups provisioned General Purpose Gen5 singles on one logical server (same `licenseType` and zone-redundant flag, not pooled) after idle, oversized and serverless checks skip their databases. It reads four weeks of hourly Maximum metrics per database (CPU, workers, data read and log write), sums absolute use per hour across the group, and picks the largest-saving subset of at least two databases that fits a smaller General Purpose Gen5 elastic pool with 60% headroom on pool limits. Savings compare vCore list rates only (storage matches when pool max size is the sum of database max sizes). The fix is review-only; the ledger books when every listed database is gone or has an `elasticPoolId`.

DTU SQL database resizing is review-only. Connections can briefly drop at the end of scaling.

## 7. Prices

USD list prices from the public Azure Retail Prices API (`prices.azure.com`). A missing or ambiguous meter leaves a finding unpriced.

Azure PAYG VM pricing looks up Linux and Windows rates by region and VM size. Resize suggestions use the regional Azure SKU catalog. Burstable, GPU, HPC, confidential, SAP/M-series and constrained-vCPU sizes need a person's judgment and are excluded from suggestions.

| Check | What it finds |
|---|---|
| `azure-idle-sql-database` | Basic, Standard and Premium single databases with low DTU usage, no sessions and no successful connections over the covered idle window. Savings use the database's regional daily compute rate. |
| `azure-idle-sql-elastic-pool` | Standard DTU elastic pools with a complete database list where every database is online, low covered pool DTU, zero pool sessions and zero successful connections on each database over the idle window. Savings use the pool's regional daily eDTU rate. |
| `azure-oversized-sql-dtu` | Standard and Premium single databases with 30 full UTC days of hourly maximum metrics. DTU, worker and session peaks must use at most 50% of the next smaller size in the same tier. Peak used space and the configured maximum must both fit in the storage included with that size. Idle findings take precedence. Savings are the difference between regional daily compute rates, scaled to a 730-hour month. |

### SQL Managed Instance

Subscription Reader covers `Microsoft.Sql/managedInstances/read`, `Microsoft.Sql/locations/instanceFailoverGroups/read`, and Monitor metrics. Both checks skip instances in pools or failover groups, passive replicas, protected instances, and instances whose failover group list could not be read.

- `azure-idle-sql-managed-instance` requires 14 full UTC days with daily maximum CPU at or below 5% and at most 1 GiB of writes across the window. Monitor has no connection metric, so confidence is low. The fix is review-only. General Purpose instances can be stopped if they have neither zone redundancy nor a Managed Instance link. The ledger verifies a stopped or deleted instance.
- `azure-oversized-sql-managed-instance` requires 30 full UTC days of CPU peaks. It suggests the next smaller Gen5 size in the same tier when projected CPU stays at or below 50% and reserved storage fits. Monitor has no memory metric, so confidence is low. Review the change with the owner because it can take hours and ends with a brief failover. The ledger verifies deletion or vCores at or below the target.

Idle findings take precedence. Estimates use 730 hours of Gen5 compute and include the SQL license meter unless the instance uses BasePrice. Non-Gen5 idle findings are unpriced. Data and backup storage stay billed.

`azure-previous-generation-vm` flags standalone running VMs on D/Ds v1–v3, A_v2, F/Fs v1–v2, and G/Gs sizes Microsoft has announced for retirement. It picks the cheapest offered D or E v5 size in the same region with at least the same vCPUs and memory, using the retail pay-as-you-go hourly delta at 730 hours. VMs with Ultra disks, ephemeral OS disks, or idle, oversized or stopped-allocated findings from the same scan are skipped. The fix is review-only. The ledger books when the VM is gone or its size is no longer the reported old size.

`azure-app-service-premium-v2` targets paid dedicated Linux or Windows App Service plans on Premium v2 (P1v2, P2v2 or P3v2). Savings are workers times the regional Premium v2 minus same-vCPU Premium v3 worker hourly rates at 730 hours. Plans already flagged idle, empty or for removal, elastic premium SKUs, ASE plans, elastic scale, or zero workers are skipped; if the same plan has an oversized-workers finding, only the remaining worker count is priced. Scale-up to Premium v3 is review-only because Premium v3 may be unavailable on the deployment unit. The ledger books when the plan is gone or its observed SKU is Premium v3 or v4.

`azure-oversized-running-vm` checks 30 full UTC days of CPU, memory and disk metrics plus 5-minute Network Out Total on standalone running VMs. A resize is suggested only when peaks leave headroom on the next smaller size in the same family and measured 5-minute egress stays at or below 100 Mbps, a conservative bound under every documented 2-vCPU bandwidth outside the A and B series (Azure limits egress per size, not ingress). When that same-family size fails only on memory headroom, the check can suggest the memory-optimized E-series size of the same generation with half the vCPUs and at least the same memory.

`azure-amd-sibling-vm` and `azure-amd-sibling-vmss` suggest the same-shape AMD D/E size in the same v4–v6 generation when pay-as-you-go is at least $10 and 3% cheaper than the running Intel size. The VM check prices before Monitor and runs after previous-generation and off-hours checks in the same scan; the scale-set check reuses the oversized VMSS gates on every instance and skips sets already flagged idle, oversized or as Spot candidates. An exact-size Shared/Single-scope VM reservation unprices within remaining quantity (one unit per instance); a same-series different size, a savings plan, or a failed coverage read keeps the row priced with a coverage note.

`azure-oversized-vmss` checks 30 full UTC days of per-instance metrics on Uniform scale sets with the same headroom and 5-minute egress peak rules as the VM check on every instance, including the same-memory E-series step when the same-family candidate fails only on memory on one or more instances. The estimate uses the hourly PAYG difference for the set's OS times capacity and 730 hours. Idle sets and sets with autoscale are skipped.

`azure-idle-aks-cluster` flags running VMSS-backed clusters when hourly Azure Monitor metrics show no ready pods outside system namespaces and kube-system reports on every day of the idle window (14 full UTC days by default). The estimate covers regular and Spot node compute at retail rates and excludes the tier fee and node OS disks. A cluster finding takes precedence over Spot findings for its pools. Stopping requires review because Azure releases the capacity and a restart can fail. The ledger verifies a stopped or deleted cluster.

`azure-aks-autoscaler-min-count` flags running VMSS-backed clusters whose autoscaled node pools sit at their minimum counts while the cluster autoscaler keeps reporting unneeded nodes (preview metric `cluster_autoscaler_unneeded_nodes_count`, hourly Average over the metric window). Savings come from lowering pool minimums so the autoscaler can remove nodes it has already marked unneeded. Pools with a `azure-spot-candidate-nonprod` finding in the same scan are priced at Spot for this check so the two savings add up to the full change. Idle AKS clusters are skipped. The ledger books a share when the observed node floor drops toward `target_nodes`, or the full saving when the cluster is deleted.

`azure-aks-nodepool-previous-generation` flags running VMSS node pools on the same retiring VM sizes as `azure-previous-generation-vm` when a cheaper D or E v5 target fits, including ephemeral OS disk size on Ephemeral pools. Clusters flagged by `azure-empty-aks-standard` or `azure-idle-aks-cluster` are skipped. Moving a pool requires a new pool and drain. The ledger books when the pool is gone or its observed node size is no longer in the retirement scope.

`azure-aks-nodepool-managed-os-disk` flags running VMSS pools on Managed OS disks when the node size supports an ephemeral OS disk of that size with 1 GiB to spare. Savings are managed Premium SSD per node from live list prices. When `azure-aks-nodepool-previous-generation` also reports the pool, the ephemeral fit is checked on the target size. Clusters flagged by empty or idle AKS checks are skipped. The ledger books when the pool is gone or its observed OS disk type is Ephemeral.

`azure-aks-nodepool-underused` flags running VMSS pools with the cluster autoscaler off and at least two regular (non-Spot) nodes when 14 days of hourly platform node CPU and memory metrics show a lower fixed count could cover peak use (with headroom for system reservations). Savings price removable nodes at pay-as-you-go VM rates; when `azure-aks-nodepool-previous-generation` also reports the pool, pricing uses that target size. Clusters flagged by `azure-empty-aks-standard` or `azure-idle-aks-cluster` are skipped. Fixes are review-only (pod requests are not visible). The ledger books when the pool is gone, node count is at or below `nodes_needed`, or the autoscaler is enabled.

`azure-aks-overrequested` flags user pools whose pod requests fill at least 60% of allocatable CPU or memory in the busiest hour while both stay at or below half of their requests over 14 days. It resolves the Container Insights workspace from the AKS `omsagent` add-on. A fixed GET query reads `Perf` for `cpuRequestNanoCores`, `cpuUsageNanoCores`, `memoryRequestBytes`, `memoryWorkingSetBytes`, `cpuAllocatableNanoCores`, and `memoryAllocatableBytes`. It uses `KubeNodeInventory` and `KubePodInventory` to group by node pool and identify system-only workloads. Only pool aggregates are returned. Reader covers `Microsoft.OperationalInsights/workspaces/read` and `Microsoft.OperationalInsights/workspaces/query/read`. Peaks count every 5-minute tick with complete container data, also the hours in which the autoscaler added or removed nodes. Savings: removable whole nodes at the pay-as-you-go rate; for an autoscaled pool, the removable share of its 14-day average node count, at most the average above the autoscaler minimum. The ledger books an autoscaled pool (also one whose autoscaler was turned on later) only once it is deleted, because its node count at scan time follows the load. Missing or denied telemetry leaves the pool unjudged.

The estimate adds 50% CPU and 25% memory headroom to peak use, caps scale-in at half the pool, and prices removable whole nodes at Retail Prices (an autoscaled pool: the removable share of its 14-day average size, at most the average above the minimum). System pools, system-only workloads, and pools at their autoscaler minimum are skipped. A same-pool underused, off-hours, or priced Spot finding, or a cluster idle finding, takes precedence. Confidence is low and fixes are review-only. For a manual pool the ledger books the observed node count reduction up to the estimate; any pool books the full amount on deletion.

`azure-aks-nodepool-off-hours` flags non-production AKS user pools backed by scale sets when the busiest node stays below the off-hours CPU limit for recurring stretches of at least six hours across four weeks. The estimate uses the pool's current node count and regional VM compute rate, with one hour per stretch reserved for startup. Retained managed OS disks keep billing. Fix comments show how to scale the user pool to zero and restore it from an Automation runbook or scheduled pipeline. The ledger verifies a listed count of zero or pool removal. Subscription Reader covers the scan's `Microsoft.ContainerService/managedClusters/read`, `Microsoft.Compute/skus/read` and `Microsoft.Insights/metrics/read` operations.

`azure-aks-standard-tier-nonprod` flags running Standard Base-tier AKS clusters whose own tags mark them non-production, with one to nine running nodes across pools, and no protect or standby tags. It prices a lower bound on the Standard Uptime SLA cluster management fee minus the optional FreeTierInfrastructureCost meter when that rate exists in the region. Clusters already flagged by `azure-empty-aks-standard` or `azure-idle-aks-cluster` in the same scan are skipped. Downgrading to Free is review-only because it removes the financially backed uptime SLA. The ledger books when the cluster tier becomes Free or the cluster is deleted.

`azure-vm-off-hours` targets up to 200 running non-production VMs per subscription (no scale-set members, AKS nodes, Spot VMs, or protect tags) that show the same off-hours idle pattern across at least two full weeks of hourly Azure Monitor metrics: CPU maximum at most min(10%, 50/vCPU) and network totals at most 1 MB. Savings use the same pay-as-you-go hourly rate as `azure-idle-running-vm`. After pricing, an exact-size same-region Shared/Single-scope VM reservation unprices within shared quantity; a same-series different size, a savings plan, or a failed reservations/savings-plan read keeps the row priced with a coverage note. Fix comments describe auto-shutdown and manual start times only; the ledger books when a stretch goes dark in the latest week or the VM is deleted.

`azure-databricks-always-on-cluster` groups VMs in a workspace's `managedResourceGroupId` by `ClusterId`. Every member requires `Vendor=Databricks` and a matching `ClusterName`. Job or pool tags exclude the cluster. An explicit production or protection tag on the workspace or any member also excludes it. The check requires hourly VM availability of 1 and peak CPU below 10% on every listed VM for the last 168 complete UTC hours. Denied reads and missing telemetry leave the check unjudged.

The low-confidence estimate uses 730 hours of VM compute at regional Azure Retail Prices. The estimate excludes eligible VM costs for exact-size reservations that match the region and scope and still have quantity available. Savings plans, same-series matches, Windows license charges and unread commitment coverage leave the relevant costs priced with a note. DBU and disk charges are outside the estimate. An attached Kubernetes PersistentVolume gets a separate review note. Live tag propagation and metric coverage are unverified. Review the cluster type, workload and auto-termination settings in Databricks. The fix bundle gives review guidance only, and the savings ledger cannot verify the change through ARM.

`azure-vmss-off-hours` targets up to 200 Uniform non-production scale sets per subscription (not AKS-managed, not Flexible orchestration, capacity at least 1, Regular priority, no protect tags) that repeat the same weekly idle stretches across at least two full weeks of hourly metrics on the scale set resource: Percentage CPU maximum at most min(10%, 50/vCPU) and network totals at most 1 MB. Scale sets already targeted by an enabled autoscale setting with a recurrence or fixed-date profile are skipped; metric-only autoscale stays eligible. Savings are idle hours a month times instance count times the same pay-as-you-go VM hourly rate; reservations and savings plans unprice findings the same way as `azure-vm-off-hours`. Scale sets flagged by `azure-idle-vmss` or `azure-oversized-vmss` in the same scan are skipped. Fix comments show `az monitor autoscale` recurrence profiles only; the ledger books when the scale set is gone, capacity is zero, a scheduled autoscale setting now targets it, or a stretch goes dark in the latest week.

`azure-flexible-server-off-hours` targets up to 200 running non-production PostgreSQL and MySQL flexible servers per subscription (no replicas, no zone-redundant HA, not already flagged by `azure-idle-flexible-server`) that repeat the same weekly idle stretches across at least two full weeks of hourly metrics: `cpu_percent` maximum at most 5% and `active_connections` maximum 0. Savings price flexible-server compute for the stopped hours (storage and backups keep billing); SameZone HA doubles the compute meter. Fix comments are stop/start schedules via Automation runbooks only; the ledger books when the server stops or a new dark stretch appears in the latest week.

`azure-spot-candidate-nonprod` targets non-production Uniform scale sets and AKS user node pools that still run regular-priority VMs (not already Spot). Savings are capacity times the pay-as-you-go minus Spot retail hourly delta at 730 hours in the resource region. Spot list prices change and Spot VMs can be evicted with short notice, so findings are low confidence and review-only. It does not read tenant reservations or savings plans. AKS-managed scale sets, system pools, capacity reservations, dedicated hosts and protected tags are skipped; scale sets flagged by `azure-idle-vmss` or `azure-oversized-vmss` in the same scan are skipped, so the same VM hours are never priced twice. The fix is review only: a scale set's or node pool's priority is set at creation, so it means a new Spot scale set or node pool.

`azure-ml-idle-min-nodes` uses Reader access to list workspaces and computes, then checks 14 full UTC days of per-cluster metrics for dedicated nodes kept running above peak job usage.

`azure-backup-orphaned-vm` lists Recovery Services vaults, protected items and vault usages per subscription. It flags Azure IaaS VM backup items whose source VM is no longer in the subscription VM list, with a last recovery point at least 7 days before the scan. Prices the protected-instance meter at half the smallest retail tier and vault backup storage when every item in the vault is an orphan candidate and usage counts match. Reader covers `Microsoft.RecoveryServices/vaults/read`, `Microsoft.RecoveryServices/Vaults/backupProtectedItems/read`, `Microsoft.RecoveryServices/Vaults/usages/read`, and `Microsoft.Compute/virtualMachines/read`.

`azure-commitment-underused` lists the tenant's reservations and savings plans once per scan (not per subscription). A succeeded commitment older than 30 days with 30-day utilization below 95% and more than seven days until expiry is flagged; priced VM reservations use retail Reservation meters, savings plans use the hourly commitment amount. Non-VM reservations and non-USD or non-hourly savings plans stay unpriced. Findings under $5/month are omitted. Fixes are review-only (widen scope, exchange or return reservations, move compute into savings plan scope). The ledger books a shrinking unused share, a full refund or exchange, or a full save when the commitment disappears from a complete list; expiry alone books nothing. Needs `Microsoft.Capacity/reservations/read` and `Microsoft.BillingBenefits/savingsPlans/read` at tenant scope (Reservations Reader and Savings plan Reader; subscription Reader is not enough).

`azure-savings-plan-to-buy` calls Cost Management benefit recommendations per subscription (30-day lookback, Single scope) for 1-year and 3-year Compute savings plans. Findings are purchase advice from Azure's own estimates, not waste: they stay out of the waste total and verified-savings ledger. When the read succeeds, duplicate savings-plan purchase advice from Azure Advisor for that subscription is dropped; reservation purchase advice from Advisor is kept. Reader on the subscription is enough for many accounts; subscription usage and cost data also needs at least Cost Management Reader (or Contributor). Enterprise Agreement accounts need permission to view charges; Microsoft Customer Agreement needs Azure charges visibility. A 403 or empty list does not prove there is nothing to buy.

`azure-reservation-to-buy` lists Consumption reservation recommendations per subscription (30-day lookback, Single scope) for Virtual Machines, SQL databases, Cosmos DB and App Service. One finding per recommendation that clears the monthly floor; 1-year and 3-year terms for the same SKU and region follow the same keep-both-only-when-3-year-saves-more rule as the savings-plan check. Findings are purchase advice only: they stay out of the waste total, verified-savings ledger and fix bundles. Azure Advisor reservation advice is kept alongside these estimates (unlike savings plans, Advisor duplicates are not dropped). Needs `Microsoft.Consumption/reservationRecommendations/read` (included in Cost Management Reader on the subscription). Enterprise Agreement and Microsoft Customer Agreement accounts need the same charge visibility as the savings-plan check. A 403 on one resource type marks the check unjudged while other types still run; an empty list does not prove there is nothing to buy.

`azure-idle-managed-hsm` flags pools awaiting activation for at least 7 days or with zero service API hits on each of 14 full UTC days. Azure charges the full hourly rate through soft deletion until purge. `azure-deleted-managed-hsm` estimates the remaining charge at the Standard B1 rate, capped at 730 hours. It skips pools with purge protection or a missing or elapsed scheduled purge date. Both fixes are review-only because purging permanently destroys the keys.

`azure-geo-redundant-nonprod` prices Hot, Cool, Cold and Archive block blob capacity on StorageV2 accounts tagged as non-production. It suggests dropping the secondary region while preserving local or zone redundancy. The change removes the account's ability to fail over to the paired region.

`azure-cold-hot-blob-account` targets StorageV2 accounts whose default access tier is Hot, with no lifecycle policy, Hot blob capacity reported on every day of the window, and no data-reading blob Transactions for 30 days (GetBlob and every operation not known to be metadata-only or a write counts as a read). The data that would move is a lower bound: Hot bytes minus the bytes written in the window and, for smart tier, minus 128 KiB per object (small objects stay hot). The saving is the Hot bill (graduated bands) minus the Hot bill for what stays and the Cool bill for what moves, less the smart-tier monitoring fee on every Hot object; Cold after 90 days is not counted. Smart tier is the fix on zone-redundant StorageV2 accounts without a hierarchical namespace, otherwise last access tracking plus a tierToCool lifecycle rule (a Cool write per blob once, shown in the evidence). When `azure-geo-redundant-nonprod` flags the same account, block-blob rates use that finding's target SKU. Findings under $5/month are omitted. Fixes are review-only. The ledger books when the account is deleted, the default tier becomes Smart, Cool or Cold, or a lifecycle policy appears.

`azure-cosmos-extra-regions-nonprod` flags Cosmos DB accounts tagged as non-production (the same tag keys as the geo-redundant storage check) that still replicate to more than one region. It prices a lower bound on savings from collapsing to the write region only: manual RU/s plus 10% of autoscale max RU/s, billed at each extra region's provisioned-throughput rate (and the write-region meter step-down when multi-region writes is on). Regional storage and zone-redundancy premiums are not priced. Serverless and single-region accounts are skipped; free tier and non-SQL APIs may still report unpriced.

`azure-cosmos-throughput-mode` compares manual and autoscale billing on SQL container and database throughput (provisioned accounts only) using 30 days of hourly `NormalizedRUConsumption` and `ProvisionedThroughput` filtered per resource. It runs after `azure-cosmos-overprovisioned-throughput` and skips resources that check already reports. Findings need at least 90% hourly coverage and a $10, 15% saving at list price; Cosmos reserved capacity may leave them unpriced. The ledger books when the throughput setting is gone or its billing mode matches the recommendation.

`azure-premium-disk-to-v2` runs after `azure-premium-disk-underused` on Premium_LRS data disks (P15 or larger) attached to zonal running VMs with host caching None. It reads the same 30-day Composite Disk maxima, sizes Premium SSD v2 IOPS and throughput with 50% headroom (capped at today's P tier, with v2's 3,000 IOPS and 125 MB/s free tier), and prices savings at eastus list rates when both are at least $10/month and 15% of the Premium bill. PremiumV2_LRS must be offered for the VM's zone (Compute Resource SKUs). Skips disks the underused check already reports. The ledger books when the disk is gone or no longer Premium_LRS.

`azure-disk-provisioned-performance` uses 30 full UTC days of daily maxima from the four Composite Disk metrics on Premium SSD v2 and Ultra disks attached to running VMs. It recommends lowering provisioned IOPS and MB/s to fit peaks with 50% headroom (rounded to 100 IOPS and 10 MB/s steps, with Azure's IOPS–throughput ratio and SKU minimums). Savings are the retail list price of billable provisioned IOPS and throughput above each meter's included amount. Findings under $5 a month are omitted. The ledger books when the disk is gone or both provisioned values are at or below the targets.

`azure-premium-fileshare-overprovisioned` targets classic premium FileStorage accounts (Premium_LRS or Premium_ZRS, not PremiumV2). It reads each share's FileCapacity, FileShareMaxUsedIOPS, FileShareMaxUsedBandwidthMiBps and FileSharePaidBurstingIOS over 30 full UTC days with hourly (PT1H) metrics filtered by share name. Any paid bursting in the window skips the share. The target GiB is the smallest whole quota that still covers data at 80% headroom and meets Azure's baseline IOPS and MiB/s formulas at 70% headroom, capped at today's quota. Savings are (quota − target) times the Premium Files provisioned GiB/month list price; findings under $10/month are omitted. The ledger books when the share is gone or its observed quota is at or under the target.

`azure-oversized-flexible-server` uses 30 full UTC days of daily maxima for CPU, memory, I/O and connections on PostgreSQL and MySQL flexible servers. It suggests one size down in the same General Purpose or Memory Optimized series. Projected CPU and I/O must stay at or below 50%, memory at or below 80%, and connections at or below half the target's default. I/O uses the larger of the vCore and IOPS-cap ratios when both IOPS caps are known. MySQL memory includes the InnoDB buffer pool. The check skips Burstable servers, servers with replication roles, unhealthy HA, and servers flagged idle.

`azure-flexible-server-ha-nonprod` flags running General Purpose or Memory Optimized PostgreSQL or MySQL flexible servers with zone-redundant or same-zone high availability, healthy HA state, and non-production environment tags. It skips replicas, Burstable tiers, protected tags, idle findings from the same scan, and servers without a retail standby-compute rate. Savings price one standby's compute at list price (standby storage is noted but not priced); when the oversized flexible-server check also reports the server, the standby is priced at that check's target SKU so the two savings add up. Disabling HA is review-only in fix bundles.

`azure-oversized-servicebus-premium` and `azure-oversized-eventhubs-premium` use the same 30-day window on namespace `NamespaceCpuUsage` and `NamespaceMemoryUsage` (Maximum, no dimension split). Each suggests one step down on the allowed Premium unit ladder when projected CPU and memory on the target stay at or below 50%. They skip capacity 1, geo-DR aliases, partitioned Service Bus namespaces, namespaces under autoscale, and idle findings from the same scan. Savings are list-priced unit hours × (current − target) capacity.

Savings cover compute at list price. PostgreSQL and MySQL HA each bill primary and standby compute at the same rate on the oversized check. A reservation can lower or strand the saving. The resize is review-only and restarts the server. The ledger verifies deletion or an observed SKU at or below the target in the same family and series.

`azure-oversized-redis` uses 30 full UTC days of daily maxima for usedmemoryRss, serverLoad and connectedclients on Standard C2–C6 and Premium P2–P5 caches (busiest shard, no dimension split). Peak used memory must stay at or below 50% of the target per-shard capacity (1 GB = 1e9 bytes), server load at or below 35%, and connections at or below 70% of the target's max. Premium geo-replication links must be absent (linkedServers readable). The check skips Basic, the smallest sizes, caches flagged idle, and caches with unread linkedServers. Savings are current minus target cache SKU list price, including Premium shard and extra-replica meters. The resize is review-only. The ledger verifies deletion or an observed SKU at or below the target in the same tier.

`azure-empty-virtual-hub` targets Standard Virtual WAN hubs that still bill with no hub virtual network connection, gateway, Azure Firewall, network virtual appliance or BGP peer. Basic hubs and Route Server hubs (no virtual WAN, with `ipConfigurations`) are out of scope. Savings use the Standard Hub Unit retail hourly rate for a full month; extra routing infrastructure units above the default deployment are noted in evidence but not priced. The verified-savings ledger records a fix only when the hub is gone. If the hub gains a connection, the finding clears but nothing is booked while the hub keeps billing.

`azure-acr-premium-unneeded` uses 30 full UTC days of hourly Total Transactions (peak requests per minute from the busiest hour, cap 2,500) and daily Maximum StorageUsed on Premium registries at least 30 days old. It skips registries using any Premium-only ARM feature (geo-replication, private endpoints, network rules, CMK, connected registries, agent pools, and similar). Savings are the Premium minus Standard registry unit list price minus billable Standard storage above 100 GiB (capped at the Premium 500 GiB included amount). Findings with non-positive savings are omitted. The ledger books when the registry is deleted or its observed SKU is Standard or Basic. Reader on the subscription covers the registry list and child collections this check reads.

`azure-hybrid-benefit-unused` flags running Windows VMs and Uniform scale sets paying the Windows Server licence in the PAYG compute rate (`licenseType` empty or `None`), and SQL VMs on `sqlServerLicenseType` PAYG with `sqlImageSku` Standard or Enterprise (Developer and Express are free; AHUB is already applied). Savings are only meaningful if you already own eligible Windows Server or SQL Server licences with Software Assurance or a subscription—it is a pricing-model finding, not idle waste. Windows savings use the difference between the Windows and Linux PAYG rates for the VM size and region. SQL savings use the global Virtual Machines Licenses meter for max(4, vCPU). Windows client images (`MicrosoftWindowsDesktop`) and VMs tagged for Azure Virtual Desktop are excluded. Reader on the subscription covers virtualMachines, virtualMachineScaleSets, and Microsoft.SqlVirtualMachine/sqlVirtualMachines.

The same check covers provisioned General Purpose and Business Critical vCore single databases, elastic pools and SQL Managed Instances with `LicenseIncluded` or an unset license type. It prices the SQL license meter at the hourly vCore rate × vCores × 730 and skips resources already flagged by an idle or oversized SQL check. Dev/Test subscriptions already waive this meter. With eligible SQL Server licences, switching to `BasePrice` requires no downtime. The fix bundle checks the current license type before applying and rolls back from `BasePrice` to `LicenseIncluded`.

`azure-firewall-premium-unneeded` uses 30 full UTC days of hourly Total DataProcessed on Premium firewalls with a firewall policy attached (not reported idle in the same run). It walks the policy and every base policy: TLS inspection, IDPS in Alert or Deny mode, transport-security certificate authority, or application rules with terminate TLS or target URLs block a finding. The busiest hour must convert to at or below 7.5 Gbit/s (a quarter of Standard's 30 Gbps rating). Savings are Premium minus Standard deployment-hour list price (VNet or Secured Virtual Hub meters); capacity-unit charges are excluded from the figure and noted in evidence. The ledger books when the firewall is deleted or its observed tier is Standard or Basic. Reader on the subscription covers azureFirewalls, firewallPolicies and ruleCollectionGroups.

`azure-unprovisioned-expressroute` flags service-provider ExpressRoute circuits still in NotProvisioned at the provider; Microsoft bills the monthly circuit fee from service-key issue until delete. Skips circuits younger than 14 days when `systemData.createdAt` is present. Prices the circuit meter from the peering location's Retail Prices zone.

`azure-idle-openai-ptu` requires 14 full UTC days of zero AzureOpenAIRequests for the deployment. It prices provisioned Global, Data Zone and Regional PTU hours at the account region's list rate. A covering PTU reservation prepays those hours, so deletion saves only once the reservation ends or is exchanged. The ledger records the list-price estimate after verifying deletion. The review script prints the model, version, SKU and capacity. Provisioned capacity may be unavailable when you try to recreate the deployment. Subscription Reader covers `Microsoft.CognitiveServices/accounts/read`, `Microsoft.CognitiveServices/accounts/deployments/read` and Monitor reads.

`azure-oversized-openai-ptu` needs 30 full UTC days of AzureOpenAIProvisionedManagedUtilizationV2 (Maximum, per deployment) and skips deployments the idle PTU check reports in the same scan. It recommends the smallest supported PTU count that keeps the observed peak under 80% and prices removable PTU-hours. A matching provisioned-throughput reservation in the tenant leaves the finding unpriced. The ledger books when the deployment is gone or its capacity is at or under the recommended PTUs. The fix lines are review-only (`az cognitiveservices account deployment create` with a lower `--sku-capacity`). Subscription Reader covers the same Cognitive Services and Monitor reads as the idle PTU check.

`azure-idle-container-app-min-replicas` requires 30 full UTC days of zero Requests on a Consumption app with ingress and only HTTP scale rules or no rules. The estimate uses idle CPU and memory list rates for the minimum replicas and leaves the monthly subscription free grant out of the calculation. Idle rates apply only while minimum replicas have very little CPU or network activity. The first request after scaling to zero can have a cold start. The ledger verifies zero minimum replicas or deletion. Subscription Reader covers `Microsoft.App/containerApps/read` and Monitor reads. The fix and rollback also require `Microsoft.App/containerApps/write`.

`azure-log-analytics-commitment-tier` lists Log Analytics workspaces and reads each workspace's Usage table for the last 31 full UTC days (Analytics ingestion only) to compare pay-as-you-go against commitment tiers. Findings need at least $25 a month and 10% savings. Workspaces on dedicated clusters are out of scope. Microsoft Sentinel workspaces are reported unpriced. The fix is review-only; the ledger books when the workspace is gone or its sku and commitment level match the recommendation.

`azure-log-analytics-retention` flags Analytics tables whose interactive retention keeps data past the free window (31 days, or 90 for App* tables, Usage and AzureActivity, or every table when Sentinel is on) while long-term retention would hold the same bytes more cheaply. Tables flagged by `azure-log-analytics-basic-plan` in the same scan are skipped. Findings need at least $10 a month savings. The ledger books when the workspace is gone or every listed table's retention is at or below its free days.

`azure-log-analytics-basic-plan` targets high-volume Analytics tables on the fixed Basic-allowed list (`ContainerLogV2`, `AppTraces`, `StorageBlobLogs`, `StorageFileLogs`, `AKSAudit`, `AKSControlPlane`; no custom tables) while the workspace stays on pay-as-you-go (not commitment tier). Basic plan limits apply in the Why text. Findings need at least $25 a month. Sentinel workspaces are unpriced. The ledger books when the table is gone or its plan is Basic.

`azure-idle-ssis-integration-runtime` requires 14 full UTC days on a Started Azure-SSIS integration runtime, read from the factory's Monitor metrics filtered by `IntegrationRuntimeName`: `IntegrationRuntimeCpuPercentage` reported every day with every daily average at or under 5% (this also proves the runtime ran the whole window), and zero `SSISPackageExecutionSucceeded`, `SSISPackageExecutionFailed`, `SSISPackageExecutionCancel` and `SSISIntegrationRuntimeStartSucceeded` (a count series with no points is zero; a partial one is not judged). Savings price every node at the Azure Data Factory v2 SSIS list rate for its size, edition and license type; SSISDB on Azure SQL bills separately and is not counted. Packages started outside Data Factory may not show in the package metrics, so confidence is medium and stopping the runtime is review-only in fix bundles. Subscription Reader covers `Microsoft.DataFactory/factories/read`, `Microsoft.DataFactory/factories/integrationRuntimes/read` and the Monitor reads.

## 8. Privacy

The ARM allowlist permits GET reads and a fixed Cost Management Query POST on scanned subscriptions. The scanner reads resource metadata, metrics, billed transfer charges and two fixed Log Analytics aggregates (the Usage table, and per-pool Container insights numbers for AKS), never log content. Findings, history and the ledger stay on your machine. Outside Azure, the only optional call is a Slack webhook you pass yourself. Retail prices are read anonymously from `prices.azure.com`.

## 9. Troubleshooting

| FIX | What to do |
|---|---|
| `credentials` / `az login` / `az isn't signed in to tenant …` | Run `az login --tenant <guid>` for that tenant; a service principal or managed identity needs a Team key |
| `-tenant` / `-subscriptions` requires a GUID | Find both with `az account show --query "{tenant:tenantId, subscription:id}" -o table` |
| `grant Reader on subscription …` | Assign Reader at subscription scope (not only a resource group) |
| `use -tenant for this subscription's Entra tenant` | Pass that subscription's tenant GUID in `-tenant` |
| `service-principal … needs a Team license` | Upgrade, or use `-auth cli` |
| `Retail Prices API: unreachable` | Allow HTTPS to `prices.azure.com` |
| Provider NOTE, not FIX | Provider not registered; nothing to scan there |

## What it scans

<details>
<summary><b>Show the 112 Azure checks</b></summary>

| Check | What it finds |
|---|---|
| Unattached managed disks | Disks in diskState Unattached, billed for capacity until deleted; Kubernetes PersistentVolume-tagged disks are medium confidence and unpriced (review reclaim policy; disk inventory cannot tell if the AKS cluster is gone) |
| Stopped-but-allocated VMs | VMs in PowerState/stopped that still incur compute; deallocate stops that charge (disks stay billed); an exact-size Shared (or Single-scope covering this subscription) VM reservation unprices up to its quantity; same-series different size or Windows stays priced with a note; a savings plan or failed coverage read keeps rows priced with a coverage note |
| Disks kept on deallocated VMs | Managed disks still attached to a PowerState/deallocated VM |
| Premium SSD disks that fit Standard SSD | Premium_LRS/ZRS disks on running VMs whose composite IOPS and throughput peaks fit the same-size Standard SSD tier (50% headroom); prices capacity gap minus Standard SSD transactions |
| Busy Premium SSD data disks cheaper as Premium SSD v2 | Premium_LRS data disks on zonal running VMs (P15+) whose peaks fit Premium SSD v2 at provisioned IOPS and MB/s with 50% headroom; prices Premium tier capacity minus v2 capacity and billable performance |
| Premium SSD v2 or Ultra disks over-provisioned | PremiumV2_LRS or UltraSSD_LRS disks on running VMs whose provisioned IOPS and MB/s exceed composite disk peaks (50% headroom); prices billable provisioned performance |
| Idle running VMs | Running VMs with covered low CPU, network and disk ops over the metric window; skips VMs with Hybrid Benefit, RHEL/SLES BYOS or other licenseType set; an exact-size reservation unprices within quantity/scope; same-series/Windows/savings plan/failed read keeps the row priced with a note |
| Idle Uniform virtual machine scale sets | Uniform scale sets with capacity and covered low CPU, network and disk ops on the set resource; an exact-size reservation unprices within quantity (capacity instances); same-series/Windows/savings plan/failed read keeps the row priced with a note |
| Non-production scale set or AKS node pool without Spot | Uniform scale sets or AKS user node pools tagged non-production that still run regular-priority VMs; priced at today's Spot list-price delta; does not read tenant reservations or savings plans; a production env tag on the pool or cluster vetoes Spot advice |
| Non-production VMs idle at the same hours every week | Running non-production VMs idle on the same weekly schedule for at least two weeks (hourly CPU and network from Azure Monitor); priced at pay-as-you-go for the deallocated hours unless an exact-size same-region Shared/Single-scope VM reservation covers them (quantity spent across findings); same-series/Windows/savings plan/failed read keeps the row priced with a coverage note; auto-shutdown fix comments only |
| Non-production scale sets idle at the same hours every week | Uniform non-production scale sets (not AKS or other service-owned) idle on the same weekly schedule for at least two weeks (hourly busiest-instance CPU and network from Azure Monitor); priced at pay-as-you-go for the instance-hours at capacity 0 unless an exact-size reservation covers them within quantity; same-series/Windows/savings plan/failed read keeps the row priced with a note; skipped when an autoscale schedule already targets the set |
| Azure ML clusters with idle minimum nodes | Azure Machine Learning compute clusters whose minimum keeps dedicated nodes running that no job used in 14 days; prices the unused nodes at the VM list rate |
| Azure Databricks clusters whose VMs ran all week with low CPU | Likely all-purpose clusters with seven full days of hourly availability and peak CPU below 10% on every listed VM. Review auto-termination in Databricks. |
| Azure VM backups still billed after the VM was deleted | Recovery Services vault VM backup items whose source VM is gone, last recovery point at least 7 days old; prices protected-instance and vault storage when the vault holds only those orphans |
| Reservations and savings plans paid for but not used | Tenant-wide reservations and savings plans with low 30-day utilization; priced VM reservations and USD hourly savings plans |
| Compute savings plans Azure Cost Management recommends buying | Subscription-scoped Compute savings plan purchase advice from Cost Management benefit recommendations (30-day lookback); not waste, not in the total or ledger |
| Reservations Azure Cost Management recommends buying | VM, SQL, Cosmos DB and App Service reservation purchase advice from Consumption reservation recommendations (30-day lookback, Single scope); not waste, not in the total or ledger |
| Managed HSM pools nobody uses | Pools awaiting activation for at least 7 days or with zero service API hits across 14 full UTC days. |
| Deleted Managed HSM pools still billed until purge | Soft-deleted pools that can be purged early. Estimates the charges through the scheduled purge date, capped at 730 hours. |
| Azure scale set one size too big | Every instance in a Uniform scale set has enough CPU, memory, disk and network headroom to move one size down in the same family. Skips idle sets and sets with autoscale; an exact-size reservation unprices within quantity/scope; same-series/Windows/savings plan/failed read keeps the row priced with a note. |
| AMD sibling for Intel D/E scale sets | Uniform scale sets on Intel D- and E-series sizes whose AMD sibling costs less per instance with the same gates on every instance; skips sets flagged idle, oversized or Spot-candidate in the same scan |
| Oversized running VMs | Running VMs whose peaks fit the next smaller available size in the same Azure SKU family; skips VMs with Hybrid Benefit, RHEL/SLES BYOS or other licenseType set; an exact-size reservation unprices within quantity/scope; same-series/Windows/savings plan/failed read keeps the row priced with a note |
| AMD sibling for Intel D/E VMs | Running Intel D- and E-series VMs whose AMD sibling with the same vCPUs and memory costs at least $10 and 3% less at pay-as-you-go; prices before Monitor; skips VMs flagged idle, oversized, stopped-allocated, previous-generation or off-hours in the same scan |
| Previous-generation running VMs | Standalone running VMs on v1–v3 sizes Microsoft has announced for retirement when a cheaper D/E v5 size in the same region has at least the same vCPUs and memory; skips Ultra or ephemeral OS disks and VMs flagged idle, oversized or stopped-allocated in the same scan |
| Unused Standard static public IPv4 | Standard static public IPv4 addresses with no IP configuration or NAT gateway |
| Idle NAT gateways | Standard NAT gateways with no subnets, or with covered zero ByteCount |
| Data-transfer charges by meter and region, from your bill | Shows last month's actual USD transfer charges when the subscription spent at least $25. Cost-only. |
| High NAT gateway and Azure Firewall data-processing charges | Estimates data processing at the retail per-GB rate for attached Standard NAT gateways and active firewalls with a matching meter. Reports resources at $20/month or more. Cost-only. |
| Empty Standard load balancers | Standard regional internal or public LBs with billable rules and empty backends |
| Idle Application Gateway v2 | Standard_v2 / WAF_v2 gateways with covered zero requests and bytes |
| VPN gateways with no connections | VPN gateways with zero connections and no point-to-site pool |
| Idle Basic Bastion | Basic Bastion hosts with covered zero sessions |
| Empty paid Linux App Service plans | Paid dedicated Linux plans with a complete empty site list |
| Empty Azure Functions Premium plans | Elastic Premium (EP1–EP3) plans with no apps; always-on instance billing continues |
| Idle paid Linux App Service plans | Paid dedicated Linux plans whose sites show covered idle traffic and low plan CPU |
| Idle DTU SQL databases | Basic, Standard and Premium single databases with covered low DTU usage, no sessions and zero successful connections |
| Oversized DTU SQL databases | Standard and Premium single databases whose usage peaks and configured size fit the next smaller size in the same tier |
| Empty Standard DTU SQL elastic pools | Active Standard DTU pools with a complete empty database list |
| Idle Standard DTU SQL elastic pools | Active Standard DTU pools with databases listed but covered low pool DTU, no pool sessions and zero successful connections on every database |
| Oversized Gen5 vCore SQL elastic pools | General Purpose or Business Critical Gen5 elastic pools whose pool-level metric peaks fit one vCore size down in the same tier |
| Unused Azure Hybrid Benefit (`azure-hybrid-benefit-unused`) | Purchase advice (not waste): Windows VMs and Uniform scale sets paying Windows Server rates, plus SQL VMs, provisioned vCore single databases, vCore elastic pools and SQL Managed Instances paying the SQL license meter. Estimate stays in Evidence and the row is unpriced, so it is not in the waste total or ledger. Savings require eligible licenses. |
| Idle Standard/Premium Azure Firewalls | Standard or Premium Firewalls with covered zero DataProcessed; hub (AZFW_Hub) firewalls are low confidence |
| Premium Azure Firewalls on Standard fit | Premium firewalls with a policy chain showing no TLS inspection, IDPS or URL filtering and busiest-hour DataProcessed under Standard headroom; prices Premium minus Standard deployment hours |
| Idle PostgreSQL/MySQL flexible servers | Running flexible servers with covered low CPU and zero active connections |
| Non-production PostgreSQL and MySQL flexible servers idle at the same hours every week | Running non-production flexible servers idle on the same weekly schedule for at least two weeks (hourly CPU and connections from Azure Monitor); priced at compute for the stopped hours; stop/start fix comments only |
| Oversized PostgreSQL/MySQL flexible servers | General Purpose and Memory Optimized servers whose covered CPU, memory, I/O and connection peaks fit the next smaller SKU in the same series |
| High availability on non-production PostgreSQL/MySQL flexible servers | Running General Purpose or Memory Optimized flexible servers with zone-redundant or same-zone HA and common dev/staging tags; prices the standby compute (and notes standby storage) |
| Idle Azure Cache for Redis | Caches with covered zero clients and commands processed; Premium geo-replication links (linkedServers) skip the cache when a peer is present, and unread links leave it unjudged |
| Oversized Azure Cache for Redis | Standard C2–C6 and Premium P2–P5 caches whose per-shard memory, server load and connection peaks fit one size down in the same tier |
| Empty AKS Standard clusters | AKS Standard clusters with every node pool at zero nodes and no autoscaling growth |
| Idle AKS clusters | Running VMSS-backed AKS clusters with no ready pods outside system namespaces over the covered idle window |
| AKS nodes the autoscaler marks unneeded held by pool minimums | Autoscaled pools at their minimum while cluster autoscaler unneeded-node counts stay positive over the metric window |
| AKS node pools on retiring VM sizes | Running VMSS node pools on sizes Microsoft announced for retirement when a cheaper same-shape v5 size fits; pool move is review-only |
| AKS node pools with billable managed OS disks | Running VMSS pools on Managed OS disks when the node size fits the same ephemeral OS size on cache or temp disk |
| Manually scaled AKS node pools with low CPU and memory use | Running VMSS pools with the autoscaler off whose 14-day node metrics show fewer nodes could carry peak use; savings are removable nodes at retail VM rates; review-only (requests not visible) |
| AKS user node pools held by pod requests far above peak use | Container Insights aggregates show requests holding capacity that right-sized workloads could free |
| Non-production AKS user node pools idle at the same hours every week | Four weeks of node CPU peaks show recurring idle stretches in non-production user pools. Estimates VM compute savings from scaling to zero on a schedule. |
| Non-production AKS clusters on the paid Standard tier | Standard Base-tier clusters with non-production cluster tags and 1–9 running nodes; prices the Standard versus Free tier management gap |
| Idle Event Hubs Premium namespaces | Premium Event Hubs namespaces with covered zero incoming and outgoing messages |
| Oversized Event Hubs Premium namespaces | Premium namespaces with two or more processing units whose covered CPU and memory peaks fit one step down |
| Idle Service Bus Premium namespaces | Premium Service Bus namespaces with covered zero incoming and outgoing messages |
| Oversized Service Bus Premium namespaces | Premium namespaces with two or more messaging units (non-partitioned) whose covered CPU and memory peaks fit one step down |
| Premium Container Registry on Standard fit | Premium registries with no Premium-only ARM settings whose hourly Transactions and StorageUsed fit Standard; prices tier gap minus extra Standard storage |
| Unused Standard public IP prefixes | Standard public IP prefixes with no allocated addresses |
| Old managed-disk snapshots | Snapshots older than `-snapshot-age` days; unpriced (Azure bills used size, which ARM does not expose) |
| Premium managed-disk snapshots | Non-incremental Premium_LRS / Premium_ZRS snapshots younger than `-snapshot-age` days; unpriced (rate gap in evidence; Azure bills used size) |
| Idle provisioned Gen5 vCore SQL databases | Single General Purpose / Business Critical Gen5 databases with covered low CPU, no sessions and zero successful connections |
| Oversized provisioned Gen5 vCore SQL databases | Single General Purpose / Business Critical Gen5 databases whose covered metric peaks fit one vCore size down in the same tier |
| Business Critical SQL databases for General Purpose | Single Business Critical Gen5 databases whose 30-day IO, log and in-memory peaks fit General Purpose at the same vCores; skips databases flagged idle or oversized |
| Provisioned General Purpose SQL databases for serverless | Single Gen5 General Purpose databases idle enough over 4 weeks of hourly metrics that serverless auto-pause would cost less; skips auto-pause blockers and databases flagged idle |
| Single General Purpose SQL databases for elastic pool | Two or more Gen5 General Purpose singles on one server (same licence type and zone redundancy) whose summed hourly peaks fit a smaller vCore elastic pool; skips databases flagged idle, oversized or serverless |
| Idle SQL Managed Instances | Ready instances with 14 covered days of low peak CPU and at most 1 GiB of writes |
| Oversized Gen5 SQL Managed Instances | Instances whose 30-day CPU peak and reserved storage fit the next smaller vCore size |
| Empty paid Windows App Service plans | Paid dedicated Windows plans with a complete empty site list |
| Idle paid Windows App Service plans | Paid dedicated Windows plans whose sites show covered idle traffic and low plan CPU |
| Oversized paid App Service plans | Paid dedicated Linux or Windows plans with three or more workers whose covered CPU and memory peaks fit fewer workers |
| Empty App Service Environments v3 | Succeeded ASEv3 with no App Service plans (the full plan list read), billed as one Windows I1v2 instance. Zone-redundant ASEs and ASEs on dedicated hosts are skipped |
| App Service plans on Premium v2 | Paid dedicated Linux or Windows Premium v2 plans (P1v2–P3v2) priced against the same-shape Premium v3 worker rate in the region |
| Idle ExpressRoute circuits | Provisioned service-provider circuits with covered zero BitsIn/BitsOut; prices the monthly circuit fee from the peering location's Retail Prices zone |
| Unprovisioned ExpressRoute circuits still billing | Service-provider circuits the provider has not provisioned; bills from service-key issue until delete; priced on the circuit monthly fee |
| Large Hot storage without lifecycle | Storage accounts with ≥1 TiB Hot blob data and no lifecycle policy; cost-only (shows Hot spend, does not guess Cool/Cold savings) |
| Hot blob data with no reads for 30 days | StorageV2 accounts with a Hot default tier, no lifecycle policy and no data-reading blob API calls for 30 days (metadata calls and writes don't count): priced as the Hot bill minus the Cool bill for the data that would move, with smart tier on zone-redundant accounts or a last-access lifecycle rule otherwise; from $5 a month |
| Geo-redundant storage on a non-production account | StorageV2 accounts tagged as non-production. Estimates block blob savings from dropping the copy in the paired region while keeping the current local or zone redundancy. |
| Premium v1 file shares over-provisioned | Premium_LRS/ZRS FileStorage shares whose provisioned quota exceeds data and baseline IOPS/throughput need (30-day PT1H metrics); priced on provisioned GiB; ledger books when quota is at or under the target |
| Idle Front Door Standard/Premium | Standard_AzureFrontDoor / Premium_AzureFrontDoor profiles with covered zero RequestCount; prices the monthly base fee only |
| Idle API Management | GA-tier services (Developer/Basic/Standard/Premium and GA v2) with covered zero Requests; prices capacity units |
| Idle Azure AI Search | Paid dedicated services with covered zero SearchQueriesPerSecond and DocumentsProcessedCount; prices SU hours for basic/S1/S2/S3 |
| Idle Synapse dedicated SQL pools | Online Synapse (and standalone DataWarehouse) pools with covered zero activity; prices DWU-hours; pause stops compute (storage keeps billing) |
| Idle Container Instances | Running container groups with covered near-zero CPU and zero network; prices Linux Standard/Spot vCPU+memory hours |
| Idle Azure-SSIS integration runtimes | Started Azure-SSIS runtimes in Data Factory with 14 days of zero package runs, zero starts and CPU at or under 5%; prices every node at the SSIS list rate (SSISDB on Azure SQL bills separately) |
| Idle Azure OpenAI provisioned throughput deployments | Global, Data Zone and Regional provisioned OpenAI deployments with zero requests on all 14 days. Prices PTU hours and flags the effect of prepaid reservations. |
| Azure OpenAI provisioned throughput deployments whose 30-day peak utilization fits on fewer PTUs | Provisioned deployments whose daily peak AzureOpenAIProvisionedManagedUtilizationV2 fits a smaller supported PTU count with peak under 80%; prices removable PTU-hours. |
| Idle Consumption Container Apps with minimum replicas | Apps with ingress and HTTP-only scaling that kept replicas warm with zero requests on all 30 days. Prices idle CPU and memory before the free grant. |
| Unused DDoS Network Protection plans | DDoS Network Protection plans with no associated VNets (or public IPs) visible; prices the Network Protection Plan meter |
| Unused private endpoints | Private endpoints with no Approved private link connection |
| Unused private DNS zones | Private DNS zones with no virtual network links and only the SOA record; priced at the marginal Zone 1 tier (0.50 first 25 zones, then 0.10) |
| Empty public DNS zones | Public zones with only their SOA and NS records ($0.50 a month each for the first 25 zones). Medium confidence: a zone may be waiting for delegation |
| Empty Standard virtual WAN hubs | Standard Virtual WAN hubs with no VNet connection, gateway, firewall, NVA or BGP peer; Route Server and Basic hubs skipped; prices the Standard Hub Unit hourly meter |
| Empty dedicated hosts | Available dedicated hosts with no virtualMachines listed; prices the host SKU Dedicated Host meter (VMSS placement UNCONFIRMED → medium confidence) |
| Unused capacity reservations | On-demand capacity reservations with unused units (sku.capacity minus allocated); skips Block, future-dated and shared groups; prices unused units at Linux PAYG |
| NetApp capacity pools with unallocated space | Auto-QoS pools whose size is well above volume quotas; prices the shrink down to max(min pool, volume sum rounded to 4 TiB); Flexible/StandardZRS unpriced |
| ExpressRoute gateways with no connections | ExpressRoute virtual network gateways with an empty connections list; prices by gateway SKU; deleting does not touch the circuit |
| Idle Stream Analytics jobs | Running Cloud jobs with covered zero InputEvents (and heartbeat); prices SU × Standard / Standard V2 tier-0; stop loses window state |
| Idle Azure Data Explorer clusters | Running clusters with covered zero queries and ingestion; unpriced (markup per-vCore UNCONFIRMED) |
| Cosmos DB overprovisioned throughput | Manual RU/s far above peak NormalizedRUConsumption; prices the shrink to max(minimumThroughput, peak×1.3); skips serverless/autoscale/free |
| Cosmos DB throughput billing mode | Manual or autoscale SQL throughput when 30 days of hourly metrics show the other mode saves ≥15% at list price; skips resources overprovisioned already flags |
| Non-production Cosmos DB extra regions | Tagged dev/test/staging and replicated to multiple regions; prices removing extra regions' provisioned throughput (lower bound) |
| Idle Analysis Services servers | Running (Succeeded) servers with covered idle metrics; prices by SKU; pausing stops compute (model persistence UNCONFIRMED) |
| Azure Advisor Cost recommendations nothing else covers | Advisor's own cost recommendations for resources no other check reports, priced from Advisor's own estimate |
| Log Analytics workspaces on the wrong pricing tier | Pay-as-you-go or commitment-tier workspaces whose last 31 days of Analytics ingestion fit a cheaper tier or pay-as-you-go |
| Log Analytics tables paying for interactive retention | Analytics tables keeping data past the free retention window when long-term retention is cheaper |
| Big Log Analytics tables that could use Basic | Analytics tables on the fixed Basic list (ContainerLogV2, AppTraces, StorageBlobLogs, StorageFileLogs, AKSAudit, AKSControlPlane) on pay-as-you-go |

</details>

Azure Advisor Cost recommendations are read too. When one matches a costhound finding on the same resource and charge, costhound's finding wins and shows Advisor's advice; otherwise they appear as `azure-advisor` findings priced from Advisor savings fields when monthly vs annual is unambiguous (never booked as fixes); subscription-scoped reservation and savings-plan advice stays purchase advice outside the waste total. `azure-savings-plan-to-buy` reads the same savings-plan estimates from Cost Management benefit recommendations and supersedes Advisor's duplicate savings-plan purchase advice when that read succeeds. `azure-reservation-to-buy` adds subscription-scoped VM, SQL, Cosmos DB and App Service reservation estimates from Consumption reservation recommendations; Advisor reservation advice is kept.

App Service plan regions are stored as ARM names (for example `westeurope`, not `west europe`), so each App Service finding gets a new ID once after upgrading past that change.
