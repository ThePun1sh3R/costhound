# Sourced by e2e-moto.sh after e2e-pro29k.sh. Pro checks: fargate-oversized,
# fargate-x86, ecs-cluster-overprovisioned, idle-dynamodb-index.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29l.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29l() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29l'
  ecs_tag='key=e2e-fixture,value=pro29l'
  # Own CIDRs (29k uses 10.48-10.50): Fargate 10.51, EC2 cluster 10.52.
  fg_vpc=$(p29 ec2 create-vpc --cidr-block 10.51.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29l-fg-vpc},{Key=e2e-fixture,Value=pro29l}]" \
    --query Vpc.VpcId)
  fg_sub=$(p29 ec2 create-subnet --vpc-id "$fg_vpc" --cidr-block 10.51.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29l-fg-sub},{Key=e2e-fixture,Value=pro29l}]" \
    --query Subnet.SubnetId)
  fg_sg=$(p29 ec2 create-security-group --group-name e2e-pro29l-fg-sg --description e2e-pro29l-fg \
    --vpc-id "$fg_vpc" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=e2e-fixture,Value=pro29l}]" \
    --query GroupId)

  # fargate-oversized: ARM64 so fargate-x86 does not also fire; large task, low peaks.
  over_cluster=e2e-pro29l-over
  over_svc=e2e-pro29l-over-svc
  over_fam=e2e-pro29l-over-td
  p29 ecs create-cluster --cluster-name "$over_cluster" --tags "$ecs_tag" > /dev/null
  p29 ecs register-task-definition --family "$over_fam" --requires-compatibilities FARGATE \
    --network-mode awsvpc --cpu 2048 --memory 8192 \
    --runtime-platform cpuArchitecture=ARM64,operatingSystemFamily=LINUX \
    --container-definitions '[{"name":"app","image":"nginx","essential":true}]' > /dev/null
  p29 ecs create-service --cluster "$over_cluster" --service-name "$over_svc" \
    --task-definition "$over_fam" --desired-count 2 --launch-type FARGATE \
    --network-configuration "awsvpcConfiguration={subnets=[$fg_sub],securityGroups=[$fg_sg]}" \
    --tags "$ecs_tag" > /dev/null

  # fargate-x86: busy x86 task (high peaks) so fargate-oversized stays silent.
  x86_cluster=e2e-pro29l-x86
  x86_svc=e2e-pro29l-x86-svc
  x86_fam=e2e-pro29l-x86-td
  p29 ecs create-cluster --cluster-name "$x86_cluster" --tags "$ecs_tag" > /dev/null
  p29 ecs register-task-definition --family "$x86_fam" --requires-compatibilities FARGATE \
    --network-mode awsvpc --cpu 1024 --memory 2048 \
    --runtime-platform cpuArchitecture=X86_64,operatingSystemFamily=LINUX \
    --container-definitions '[{"name":"app","image":"nginx","essential":true}]' > /dev/null
  p29 ecs create-service --cluster "$x86_cluster" --service-name "$x86_svc" \
    --task-definition "$x86_fam" --desired-count 2 --launch-type FARGATE \
    --network-configuration "awsvpcConfiguration={subnets=[$fg_sub],securityGroups=[$fg_sg]}" \
    --tags "$ecs_tag" > /dev/null

  # fargate-oversized, no signal vs a low signal (ARM64, 1 vCPU / 2 GB each):
  # "nomem" has a CPU peak and no MemoryUtilization series at all -> never
  # sized, listed in "skipped"; "tiny" peaks at 0.4% / 0.3% -> a real reading,
  # sized down to the Fargate floor like any other.
  sig_cluster=e2e-pro29l-sig
  nomem_svc=e2e-pro29l-nomem-svc
  tiny_svc=e2e-pro29l-tiny-svc
  sig_fam=e2e-pro29l-sig-td
  p29 ecs create-cluster --cluster-name "$sig_cluster" --tags "$ecs_tag" > /dev/null
  p29 ecs register-task-definition --family "$sig_fam" --requires-compatibilities FARGATE \
    --network-mode awsvpc --cpu 1024 --memory 2048 \
    --runtime-platform cpuArchitecture=ARM64,operatingSystemFamily=LINUX \
    --container-definitions '[{"name":"app","image":"nginx","essential":true}]' > /dev/null
  for sig_svc in "$nomem_svc" "$tiny_svc"; do
    p29 ecs create-service --cluster "$sig_cluster" --service-name "$sig_svc" \
      --task-definition "$sig_fam" --desired-count 2 --launch-type FARGATE \
      --network-configuration "awsvpcConfiguration={subnets=[$fg_sub],securityGroups=[$fg_sg]}" \
      --tags "$ecs_tag" > /dev/null
  done

  # ecs-cluster-overprovisioned: 6 identical Linux m5.xlarge nodes, low reservation peaks.
  ec_vpc=$(p29 ec2 create-vpc --cidr-block 10.52.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29l-ec-vpc},{Key=e2e-fixture,Value=pro29l}]" \
    --query Vpc.VpcId)
  ec_suba=$(p29 ec2 create-subnet --vpc-id "$ec_vpc" --cidr-block 10.52.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29l-ec-a},{Key=e2e-fixture,Value=pro29l}]" \
    --query Subnet.SubnetId)
  ec_subb=$(p29 ec2 create-subnet --vpc-id "$ec_vpc" --cidr-block 10.52.2.0/24 --availability-zone "${region}b" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29l-ec-b},{Key=e2e-fixture,Value=pro29l}]" \
    --query Subnet.SubnetId)
  ami=$(p29 ec2 describe-images --owners amazon --query "Images[?Platform!='windows'] | [0].ImageId")
  ec_cluster=e2e-pro29l-ec2
  p29 ecs create-cluster --cluster-name "$ec_cluster" --tags "$ecs_tag" > /dev/null
  for i in 0 1 2 3 4 5; do
    if [ $((i % 2)) -eq 0 ]; then
      sub="$ec_suba"
    else
      sub="$ec_subb"
    fi
    iid=$(p29 ec2 run-instances --image-id "$ami" --instance-type m5.xlarge --count 1 --subnet-id "$sub" \
      --no-associate-public-ip-address \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29l-ec-n$i},{Key=e2e-fixture,Value=pro29l}]" \
      --query 'Instances[0].InstanceId')
    p29 ecs register-container-instance --cluster "$ec_cluster" \
      --instance-identity-document "{\"instanceId\":\"$iid\"}" > /dev/null
  done
  # Tiny EC2 task so RegisteredCPU/Mem floors pass (moto defaults ~4096/7482; patch sets 16384 mem).
  p29 ecs register-task-definition --family e2e-pro29l-ec-td --requires-compatibilities EC2 \
    --cpu 256 --memory 512 \
    --container-definitions '[{"name":"app","image":"nginx","essential":true,"memory":512,"cpu":256}]' > /dev/null
  p29 ecs create-service --cluster "$ec_cluster" --service-name e2e-pro29l-ec-svc \
    --task-definition e2e-pro29l-ec-td --desired-count 1 --launch-type EC2 \
    --tags "$ecs_tag" > /dev/null

  # idle-dynamodb-index: on-demand table with one idle GSI (own name; do not touch 29e tables).
  ddb_tb=e2e-pro29l-idx
  ddb_ix=e2e-pro29l-by-user
  p29 dynamodb create-table --table-name "$ddb_tb" --billing-mode PAY_PER_REQUEST \
    --attribute-definitions AttributeName=pk,AttributeType=S AttributeName=gsi1,AttributeType=S \
    --key-schema AttributeName=pk,KeyType=HASH \
    --global-secondary-indexes "IndexName=$ddb_ix,KeySchema=[{AttributeName=gsi1,KeyType=HASH}],Projection={ProjectionType=ALL}" \
    --tags "$tag" > /dev/null

  python3 - "$dir" "$region" "$over_cluster" "$over_svc" "$x86_cluster" "$x86_svc" "$ec_cluster" "$ddb_tb" "$ddb_ix" \
    "$sig_cluster" "$nomem_svc" "$tiny_svc" <<'PY'
# Metric windows:
# fargate-oversized / fargate-x86 CPU+Memory: ecsQueries → statMetrics
#   (usage.go) [now-max(days,1)*24h, now), Period 86400, Maximum.
#   With -usage-days 0 that is the last 24 hours from the scan.
# ecs-cluster-overprovisioned: loadECSClusterReservations strictPeriodSeries
#   Period 3600, Maximum, the 14 whole UTC days before today's 00:00 UTC (end = now
#   truncated to the UTC day). One more point at today's 00:00 keeps 14 days in the
#   window when the scan starts after the next UTC midnight.
#   ecsReservationPeak needs one sample on each of 14 distinct UTC days.
# idle-dynamodb-index: loadIndexUse periodSeries Period 86400 Sum,
#   end = UTC midnight, span IndexWindowDays (90). TableReports needs
#   ≥89 table-read days; IndexSince needs a GSI write before end-(90-7)d.
#   Plant nothing for GSI ConsumedReadCapacityUnits (idle = absent → 0).
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

(output, region, over_cluster, over_svc, x86_cluster, x86_svc, ec_cluster, ddb_tb, ddb_ix,
 sig_cluster, nomem_svc, tiny_svc) = sys.argv[1:]
now = datetime.now(timezone.utc)
in_win = now - timedelta(hours=14)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
idx_end = midnight
idx_start = idx_end - timedelta(days=90)
res_start = midnight - timedelta(days=14)


def point(metric, value, at, dims):
    return {
        "MetricName": metric,
        "Value": value,
        "Timestamp": at.isoformat(),
        "Dimensions": [{"Name": k, "Value": v} for k, v in dims],
    }


def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i : i + 250]))


# One Maximum sample inside the 24h tail window per service.
# Oversized peaks 10%/4% of 2048/8192 → need 256/436 → recommend 256/512
# (the Fargate floor). Same % after that fix is sized-right (no smaller size).
write_batches(
    "fg-over",
    [
        point("CPUUtilization", 10.0, in_win, [("ClusterName", over_cluster), ("ServiceName", over_svc)]),
        point("MemoryUtilization", 4.0, in_win, [("ClusterName", over_cluster), ("ServiceName", over_svc)]),
    ],
)
write_batches(
    "fg-x86",
    [
        point("CPUUtilization", 85.0, in_win, [("ClusterName", x86_cluster), ("ServiceName", x86_svc)]),
        point("MemoryUtilization", 90.0, in_win, [("ClusterName", x86_cluster), ("ServiceName", x86_svc)]),
    ],
)
# No signal: a CPU peak only, MemoryUtilization never published. Low signal:
# both published, 0.4% and 0.3% (need 5 CPU units and 8 MiB -> 256/512).
write_batches(
    "fg-sig",
    [
        point("CPUUtilization", 10.0, in_win, [("ClusterName", sig_cluster), ("ServiceName", nomem_svc)]),
        point("CPUUtilization", 0.4, in_win, [("ClusterName", sig_cluster), ("ServiceName", tiny_svc)]),
        point("MemoryUtilization", 0.3, in_win, [("ClusterName", sig_cluster), ("ServiceName", tiny_svc)]),
    ],
)

# Peak 25% → with 6 nodes floor=2 AZs: target max(2, ceil(25*6/80))=2, removable=4.
res_pts = []
for i in range(15):
    at = res_start + timedelta(days=i, hours=3) if i < 14 else midnight
    res_pts.append(point("CPUReservation", 25.0, at, [("ClusterName", ec_cluster)]))
    res_pts.append(point("MemoryReservation", 25.0, at, [("ClusterName", ec_cluster)]))
write_batches("ecs-res", res_pts)

# Table reads every day (TableReports + not stale); GSI writes every day (IndexSince + $);
# no GSI reads.
ddb_pts = []
for i in range(90):
    at = idx_start + timedelta(days=i, hours=12)
    ddb_pts.append(point("ConsumedReadCapacityUnits", 1_000_000.0, at, [("TableName", ddb_tb)]))
    ddb_pts.append(
        point(
            "ConsumedWriteCapacityUnits",
            100_000.0,
            at,
            [("TableName", ddb_tb), ("GlobalSecondaryIndexName", ddb_ix)],
        )
    )
# A point inside the last 24h so dynamodb-table-class sees heavy table traffic.
ping = now - timedelta(hours=6)
ddb_pts.append(point("ConsumedReadCapacityUnits", 1_000_000.0, ping, [("TableName", ddb_tb)]))
ddb_pts.append(point("ConsumedWriteCapacityUnits", 50_000.0, ping, [("TableName", ddb_tb)]))
write_batches("ddb-idx", ddb_pts)
PY

  for batch in "$dir"/fg-over-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/ECS --metric-data "file://$batch"
  done
  for batch in "$dir"/fg-x86-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/ECS --metric-data "file://$batch"
  done
  for batch in "$dir"/fg-sig-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/ECS --metric-data "file://$batch"
  done
  for batch in "$dir"/ecs-res-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/ECS --metric-data "file://$batch"
  done
  for batch in "$dir"/ddb-idx-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/DynamoDB --metric-data "file://$batch"
  done

  scan_pro29l before

  p29 ecs tag-resource --resource-arn "arn:aws:ecs:${region}:123456789012:service/${over_cluster}/${over_svc}" \
    --tags key=costhound-e2e,value=partial > /dev/null
  p29 ecs tag-resource --resource-arn "arn:aws:ecs:${region}:123456789012:service/${x86_cluster}/${x86_svc}" \
    --tags key=costhound-e2e,value=partial > /dev/null
  p29 ecs tag-resource --resource-arn "arn:aws:ecs:${region}:123456789012:cluster/${ec_cluster}" \
    --tags key=costhound-e2e,value=partial > /dev/null
  p29 dynamodb tag-resource --resource-arn "arn:aws:dynamodb:${region}:123456789012:table/${ddb_tb}" \
    --tags Key=costhound-e2e,Value=partial > /dev/null
  scan_pro29l partial

  # fargate-oversized Fix: register a smaller revision, then update-service (fargate.go).
  p29 ecs register-task-definition --family "$over_fam" --requires-compatibilities FARGATE \
    --network-mode awsvpc --cpu 256 --memory 512 \
    --runtime-platform cpuArchitecture=ARM64,operatingSystemFamily=LINUX \
    --container-definitions '[{"name":"app","image":"nginx","essential":true}]' > /dev/null
  over_rev=$(p29 ecs describe-task-definition --task-definition "$over_fam" --query 'taskDefinition.revision')
  p29 ecs update-service --cluster "$over_cluster" --service "$over_svc" \
    --task-definition "${over_fam}:${over_rev}" > /dev/null

  # fargate-x86 Fix: register ARM64 revision, then update-service (fargate_x86_pro.go).
  p29 ecs register-task-definition --family "$x86_fam" --requires-compatibilities FARGATE \
    --network-mode awsvpc --cpu 1024 --memory 2048 \
    --runtime-platform cpuArchitecture=ARM64,operatingSystemFamily=LINUX \
    --container-definitions '[{"name":"app","image":"nginx","essential":true}]' > /dev/null
  x86_rev=$(p29 ecs describe-task-definition --task-definition "$x86_fam" --query 'taskDefinition.revision')
  p29 ecs update-service --cluster "$x86_cluster" --service "$x86_svc" \
    --task-definition "${x86_fam}:${x86_rev}" > /dev/null

  # ecs-cluster-overprovisioned Fix: drain then remove instances (ecs_capacity_pro.go).
  # Moto has no ASG→ECS link, so after DRAINING we deregister (scale-in).
  # Peak 25% on 6 nodes wants target 2 (= AZ floor); drain/deregister 4.
  IFS=$'\t' read -r -a ci_list <<< "$(p29 ecs list-container-instances --cluster "$ec_cluster" --query 'containerInstanceArns')"
  drain0=${ci_list[0]}
  drain1=${ci_list[1]}
  drain2=${ci_list[2]}
  drain3=${ci_list[3]}
  p29 ecs update-container-instances-state --cluster "$ec_cluster" \
    --container-instances "$drain0" "$drain1" "$drain2" "$drain3" --status DRAINING > /dev/null
  for arn in "$drain0" "$drain1" "$drain2" "$drain3"; do
    p29 ecs deregister-container-instance --cluster "$ec_cluster" --container-instance "$arn" --force > /dev/null
  done

  # idle-dynamodb-index Fix: delete the GSI (ddbindex.go).
  p29 dynamodb update-table --table-name "$ddb_tb" \
    --global-secondary-index-updates "[{\"Delete\":{\"IndexName\":\"${ddb_ix}\"}}]" > /dev/null

  scan_pro29l fixed

  python3 - "$dir" "$region" "$over_cluster" "$over_svc" "$x86_cluster" "$x86_svc" "$ec_cluster" "$ddb_tb" "$ddb_ix" \
    "$sig_cluster" "$nomem_svc" "$tiny_svc" <<'PY'
import json
import math
from pathlib import Path
import sys

(output, region, over_cluster, over_svc, x86_cluster, x86_svc, ec_cluster, ddb_tb, ddb_ix,
 sig_cluster, nomem_svc, tiny_svc) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# AmazonECS Fargate rows from the fake (e2e-moto.sh); same as FargateRates
# fallback in ecs_idle_pro.go (offer 20261111234623, verified 2026-11-23).
ARM_VCPU, ARM_GB = 0.03238, 0.00356
X86_VCPU, X86_GB = 0.04048, 0.004445
# AmazonEC2 BoxUsage:m5.xlarge from the fake (live us-east-1 list, checked 2026-11-30).
M5_HOUR = 0.192
# DynamoDB rows already served for pro 11-29e (ddbTestPrices, checked 2026-11-29).
DDB_STORE = 0.25
DDB_WRU = 0.0000006250
GSI_GIB = 30.0
TABLE_GIB = 5.0
WRITE_PER_DAY = 100_000.0
INDEX_DAYS = 90


def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} parked={run.get('parked', [])} "
        f"unjudged={run.get('unjudged', [])} skipped={run.get('skipped')}"
    )


def matches(report, check, key):
    return sorted(
        [f for f in report.get("findings", []) if f["check"] == check and f.get("key", f["resource"]) == key],
        key=lambda f: f.get("id", f["resource"]),
    )


def one(report, check, key):
    got = matches(report, check, key)
    if len(got) != 1:
        fail(f"expected one {check} for {key!r}, got {len(got)}", report)
    return got[0]


for run in (before, partial, fixed):
    if run.get("plan") != "team" or run.get("regions") != [region]:
        fail(f"plan/regions: {run.get('plan')} {run.get('regions')}", run)

over_key = f"ecs-service/{over_cluster}/{over_svc}"
x86_key = f"ecs-service/{x86_cluster}/{x86_svc}"
ec_arn = f"arn:aws:ecs:{region}:123456789012:cluster/{ec_cluster}"
ddb_key = f"{ddb_tb}/{ddb_ix}"

# fargate-oversized: 2×(2 vCPU/8 GB ARM) → 0.25 vCPU/0.5 GB; peaks 10%/4%.
hour = lambda c, m, v, g: (c / 1024) * v + (m / 1024) * g
over_amt = (hour(2048, 8192, ARM_VCPU, ARM_GB) - hour(256, 512, ARM_VCPU, ARM_GB)) * 2 * HOURS
# fargate-x86: 2×(1 vCPU/2 GB) x86→ARM delta.
x86_amt = ((X86_VCPU - ARM_VCPU) * 1 + (X86_GB - ARM_GB) * 2) * 2 * HOURS
# ecs-cluster-overprovisioned: 6→2, removable 4 × m5.xlarge.
ec_amt = 4 * M5_HOUR * HOURS
# idle-dynamodb-index: GSI 30 GiB after free tier on 35 GiB region total + write units.
pool_gb = TABLE_GIB + GSI_GIB
over = lambda v: max(0.0, v - 25.0)
store = (over(pool_gb) - over(pool_gb - GSI_GIB)) * DDB_STORE
writes = WRITE_PER_DAY * INDEX_DAYS * 30.4375 / INDEX_DAYS
ddb_amt = store + writes * DDB_WRU

checks = {}

orig_over = one(before, "fargate-oversized", over_key)
checks["fargate-oversized"] = (over_key, orig_over)
if not orig_over.get("priced") or not math.isclose(orig_over.get("monthly_usd", 0), over_amt, abs_tol=0.08):
    fail(f"fargate-oversized amount want {over_amt:.4f} got {orig_over.get('monthly_usd')}", before)
for k, v in {
    "cluster": over_cluster,
    "service": over_svc,
    "cpu": "2048",
    "memory": "8192",
    "to_cpu": "256",
    "to_memory": "512",
    "tasks": "2",
    "arch": "arm64",
    "cpu_peak": "10",
    "mem_peak": "4",
    "window_days": "1",
}.items():
    if orig_over.get("facts", {}).get(k) != v:
        fail(f"fargate-oversized fact {k} want {v!r} got {orig_over.get('facts', {}).get(k)!r}", before)

# No signal is said, never sized and never dropped: the service with no
# MemoryUtilization series is in "skipped" in every run, with no finding. A
# real peak, however low (0.4% / 0.3%), is a reading: sized to the floor.
nomem_key = f"ecs-service/{sig_cluster}/{nomem_svc}"
tiny_key = f"ecs-service/{sig_cluster}/{tiny_svc}"
for name, run in (("before", before), ("partial", partial), ("fixed", fixed)):
    if matches(run, "fargate-oversized", nomem_key):
        fail(f"{name}: fargate-oversized sized a service with no memory series", run)
    notes = [s for s in run.get("skipped") or [] if s.get("what") == "cloudwatch:ECSUtilization"]
    want = {
        "region": region,
        "what": "cloudwatch:ECSUtilization",
        "resource": nomem_key,
        "error": "no MemoryUtilization data for the whole 1-day window: can't tell if it's oversized",
    }
    if notes != [want]:
        fail(f"{name}: want one no-signal note {want}, got {notes}", run)
    tiny = one(run, "fargate-oversized", tiny_key)
    tiny_amt = (hour(1024, 2048, ARM_VCPU, ARM_GB) - hour(256, 512, ARM_VCPU, ARM_GB)) * 2 * HOURS
    if not tiny.get("priced") or not math.isclose(tiny.get("monthly_usd", 0), tiny_amt, abs_tol=0.08):
        fail(f"{name}: tiny fargate-oversized amount want {tiny_amt:.4f} got {tiny.get('monthly_usd')}", run)
    for k, v in {"cpu": "1024", "memory": "2048", "to_cpu": "256", "to_memory": "512", "cpu_peak": "0", "mem_peak": "0"}.items():
        if tiny.get("facts", {}).get(k) != v:
            fail(f"{name}: tiny fargate-oversized fact {k} want {v!r} got {tiny.get('facts', {}).get(k)!r}", run)

orig_x86 = one(before, "fargate-x86", x86_key)
checks["fargate-x86"] = (x86_key, orig_x86)
if not orig_x86.get("priced") or not math.isclose(orig_x86.get("monthly_usd", 0), x86_amt, abs_tol=0.08):
    fail(f"fargate-x86 amount want {x86_amt:.4f} got {orig_x86.get('monthly_usd')}", before)
for k, v in {
    "cluster": x86_cluster,
    "service": x86_svc,
    "cpu": "1024",
    "memory": "2048",
    "tasks": "2",
    "arch": "x86_64",
}.items():
    if orig_x86.get("facts", {}).get(k) != v:
        fail(f"fargate-x86 fact {k} want {v!r} got {orig_x86.get('facts', {}).get(k)!r}", before)

orig_ec = one(before, "ecs-cluster-overprovisioned", ec_arn)
checks["ecs-cluster-overprovisioned"] = (ec_arn, orig_ec)
if not orig_ec.get("priced") or not math.isclose(orig_ec.get("monthly_usd", 0), ec_amt, abs_tol=0.08):
    fail(f"ecs-cluster-overprovisioned amount want {ec_amt:.4f} got {orig_ec.get('monthly_usd')}", before)
for k, v in {
    "cluster": ec_cluster,
    "instance_type": "m5.xlarge",
    "instances": "6",
    "removable": "4",
    "cpu_res_peak": "25",
    "mem_res_peak": "25",
    "managed_scaling": "DISABLED",
}.items():
    if orig_ec.get("facts", {}).get(k) != v:
        fail(f"ecs-cluster-overprovisioned fact {k} want {v!r} got {orig_ec.get('facts', {}).get(k)!r}", before)

orig_ddb = one(before, "idle-dynamodb-index", ddb_key)
checks["idle-dynamodb-index"] = (ddb_key, orig_ddb)
if not orig_ddb.get("priced") or not math.isclose(orig_ddb.get("monthly_usd", 0), ddb_amt, abs_tol=0.08):
    fail(f"idle-dynamodb-index amount want {ddb_amt:.4f} got {orig_ddb.get('monthly_usd')}", before)
for k, v in {
    "table": ddb_tb,
    "index": ddb_ix,
    "class": "Standard",
    "billing": "on-demand",
    "window_days": "90",
}.items():
    if orig_ddb.get("facts", {}).get(k) != v:
        fail(f"idle-dynamodb-index fact {k} want {v!r} got {orig_ddb.get('facts', {}).get(k)!r}", before)

for check, (key, _f) in checks.items():
    if not matches(partial, check, key):
        fail(f"partial {check}: finding must remain", partial)
if partial.get("ledger", {}).get("this_run_fixes", 0) != 0:
    fail("partial: must not book", partial)

for check, (key, _f) in checks.items():
    if matches(fixed, check, key):
        fail(f"fixed {check}: finding must be gone", fixed)

resolved = sorted(fixed.get("diff", {}).get("resolved") or [], key=lambda d: d.get("id", ""))
for check, (_key, orig) in checks.items():
    if not any(d.get("id") == orig.get("id") for d in resolved):
        fail(f"fixed {check}: missing from diff.resolved", fixed)

priced = (
    "fargate-oversized",
    "fargate-x86",
    "ecs-cluster-overprovisioned",
    "idle-dynamodb-index",
)
entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") in priced}
if set(booked) != set(priced):
    fail(f"ledger: want {set(priced)} got {set(booked)}", fixed)
for check, e in booked.items():
    f = checks[check][1]
    if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (f.get("id"), f.get("resource"), f.get("monthly_usd")):
        fail(f"ledger mismatch {check}: {e} vs {f}", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != len(priced):
    fail(f"fixed: ledger must book {len(priced)} priced fixes", fixed)

print(
    "E2E PASS (pro 11-29l): fargate-oversized (a service with no memory series listed as not checked, a low peak sized), fargate-x86, ecs-cluster-overprovisioned, idle-dynamodb-index"
)
PY
)
