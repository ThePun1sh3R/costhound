# Sourced by e2e-moto.sh after e2e-pro29n.sh. Pro checks: idle-memorydb,
# opensearch-oversized, redshift-oversized, emr-no-auto-termination.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29o.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29o() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29o'
  # Own CIDRs (29n uses 10.56-10.57): MemoryDB 10.58, Redshift 10.59, EMR 10.60.
  # OpenSearch stays public (no VPC).

  # idle-memorydb (idle_memorydb.go): Usage non-nil; status available; MemDBLooksIdle
  # (node dims from ListMetrics match Nodes; CPU reporting; MemDBCommands==0;
  # CurrConnections Maximum <=4); age >= usage-days (0 ⇒ no age gate); priced
  # when MemDBHour has a single On-Demand NodeUsage row (Engine empty from moto
  # ⇒ Redis path NodeUsage:<type>, not :Valkey). Plant CPU + CurrConnections
  # only; absent command families read as 0. No Multi-Region. num_replicas=0
  # ⇒ one node. No other check owns MemoryDB.
  mdb_vpc=$(p29 ec2 create-vpc --cidr-block 10.58.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29o-mdb-vpc},{Key=e2e-fixture,Value=pro29o}]" \
    --query Vpc.VpcId)
  mdb_suba=$(p29 ec2 create-subnet --vpc-id "$mdb_vpc" --cidr-block 10.58.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29o-mdb-a},{Key=e2e-fixture,Value=pro29o}]" \
    --query Subnet.SubnetId)
  mdb_subb=$(p29 ec2 create-subnet --vpc-id "$mdb_vpc" --cidr-block 10.58.2.0/24 --availability-zone "${region}b" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29o-mdb-b},{Key=e2e-fixture,Value=pro29o}]" \
    --query Subnet.SubnetId)
  p29 memorydb create-subnet-group --subnet-group-name e2e-pro29o-mdb-subg \
    --description e2e-pro29o --subnet-ids "$mdb_suba" "$mdb_subb" \
    --tags "$tag" > /dev/null
  mdb_name=e2e-pro29o-mdb
  # TLSEnabled=false ⇒ moto forces ACL open-access (no create-acl needed).
  p29 memorydb create-cluster --cluster-name "$mdb_name" --node-type db.t4g.small \
    --subnet-group-name e2e-pro29o-mdb-subg --acl-name open-access --num-shards 1 --num-replicas-per-shard 0 \
    --no-tls-enabled --tags "$tag" > /dev/null
  mdb_arn=$(p29 memorydb describe-clusters --cluster-name "$mdb_name" --query 'Clusters[0].ARN')
  # Moto names nodes {cluster}-{shard}-{n}: e2e-pro29o-mdb-0001-001
  mdb_node=$(p29 memorydb describe-clusters --cluster-name "$mdb_name" --show-shard-details \
    --query 'Clusters[0].Shards[0].Nodes[0].Name')

  # opensearch-oversized (opensearch_sizing_pro.go): ARN set; not SizingUnjudged;
  # SizingTarget set (m6g.xlarge.search→m6g.large.search with gp3 ≤1024 GiB);
  # not on extended support; DomainRequests not (seen && 0 && reporting) —
  # plant positive OpenSearchRequests. Metrics (complete UTC days): CPU Maximum
  # ≤25, JVM ≤45, FreeStorageSpace Minimum in [0.3×,1×] volume MiB, Shards.active
  # under target heap capacity, KNNGraphMemoryUsagePercentage Maximum 0 (plant
  # zero). Priced when reservations readable and empty and SizingHourly>0.
  # idle-opensearch stays clear with positive requests.
  os_name=e2e-pro29o-os
  p29 opensearch create-domain --domain-name "$os_name" --engine-version OpenSearch_2.17 \
    --cluster-config InstanceType=m6g.xlarge.search,InstanceCount=2 \
    --ebs-options EBSEnabled=true,VolumeType=gp3,VolumeSize=100 \
    --tag-list "$tag" > /dev/null
  os_arn=$(p29 opensearch describe-domain --domain-name "$os_name" --query 'DomainStatus.ARN')
  os_account=123456789012

  # redshift-oversized (redshift_sizing_pro.go): ARN set; SizingDays>0; SizingType
  # set (4×ra3.xlplus→3×ra3.xlplus via DescribeNodeConfigurationOptions shim);
  # not redshiftLooksIdle (plant DatabaseConnections>0). Created before the UTC
  # window start (moto init shim backdates e2e-pro29o-). CPU Maximum ≤25 and
  # disk ≤40 on Leader+Compute-*; reservations empty success. Team off-hours
  # needs 2 weeks of hourly data — absent here ⇒ full HoursPerMonth.
  # idle-redshift needs Connections==0 with reporting: our positive connections
  # keep it clear.
  rs_vpc=$(p29 ec2 create-vpc --cidr-block 10.59.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29o-rs-vpc},{Key=e2e-fixture,Value=pro29o}]" \
    --query Vpc.VpcId)
  rs_sub=$(p29 ec2 create-subnet --vpc-id "$rs_vpc" --cidr-block 10.59.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29o-rs-sub},{Key=e2e-fixture,Value=pro29o}]" \
    --query Subnet.SubnetId)
  p29 redshift create-cluster-subnet-group --cluster-subnet-group-name e2e-pro29o-rs-subg \
    --description e2e-pro29o --subnet-ids "$rs_sub" --tags "$tag" > /dev/null
  rs_id=e2e-pro29o-rs
  p29 redshift create-cluster --cluster-identifier "$rs_id" --node-type ra3.xlplus \
    --number-of-nodes 4 --master-username e2e --master-user-password e2e-rs-pwd-1 \
    --cluster-subnet-group-name e2e-pro29o-rs-subg --tags "$tag" > /dev/null
  rs_arn="arn:aws:redshift:${region}:123456789012:cluster:${rs_id}"

  # emr-no-auto-termination (emr_auto_term_pro.go): active state; release ≥5.30
  # / ≥6.1; TerminationKnown (GetAutoTerminationPolicy shim); AutoTerminate
  # false; HasAutoTermPolicy false. Unpriced by design (pricing.go). Yields to
  # idle-emr when that fires — plant no IsIdle/HDFS so idle-emr stays unjudged.
  # Own IAM roles (do not borrow). gp3 root on instances via InstanceGroups EBS.
  emr_vpc=$(p29 ec2 create-vpc --cidr-block 10.60.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29o-emr-vpc},{Key=e2e-fixture,Value=pro29o}]" \
    --query Vpc.VpcId)
  emr_sub=$(p29 ec2 create-subnet --vpc-id "$emr_vpc" --cidr-block 10.60.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29o-emr-sub},{Key=e2e-fixture,Value=pro29o}]" \
    --query Subnet.SubnetId)
  p29 iam create-role --role-name e2e-pro29o-emr-service --tags "$tag" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"elasticmapreduce.amazonaws.com"},"Action":"sts:AssumeRole"}]}' > /dev/null
  p29 iam create-role --role-name e2e-pro29o-emr-ec2 --tags "$tag" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' > /dev/null
  p29 iam create-instance-profile --instance-profile-name e2e-pro29o-emr-ec2 --tags "$tag" > /dev/null
  p29 iam add-role-to-instance-profile --instance-profile-name e2e-pro29o-emr-ec2 --role-name e2e-pro29o-emr-ec2 > /dev/null
  emr_name=e2e-pro29o-emr
  emr_id=$(p29 emr create-cluster --name "$emr_name" --release-label emr-7.0.0 \
    --applications Name=Spark \
    --instance-groups '[{"Name":"Master","InstanceGroupType":"MASTER","InstanceType":"m5.xlarge","InstanceCount":1,"EbsConfiguration":{"EbsBlockDeviceConfigs":[{"VolumeSpecification":{"VolumeType":"gp3","SizeInGB":32}}]}},{"Name":"Core","InstanceGroupType":"CORE","InstanceType":"m5.xlarge","InstanceCount":1,"EbsConfiguration":{"EbsBlockDeviceConfigs":[{"VolumeSpecification":{"VolumeType":"gp3","SizeInGB":32}}]}}]' \
    --service-role e2e-pro29o-emr-service \
    --ec2-attributes "InstanceProfile=e2e-pro29o-emr-ec2,SubnetId=$emr_sub" \
    --no-auto-terminate --tags e2e-fixture=pro29o --query ClusterId)

  python3 - "$dir" "$region" "$mdb_name" "$mdb_node" "$os_name" "$os_account" "$rs_id" <<'PY'
# Metric windows:
# idle-memorydb (memdbIdleQueries → statMetrics/readMetricWindow):
#   [now - max(usageDays,1)*24h, now), Period 86400. With -usage-days 0 that is
#   the last 24h from the scan. CPU Sum (reporting proof); CurrConnections
#   Maximum; command families Sum — plant nothing for commands (absent ⇒ 0).
# opensearch-oversized (loadOpenSearchOversized → readMetricWindow completeDays):
#   end=today 00:00 UTC, start=end-max(usageDays,1)d, Period 86400. Plant one
#   point per metric on yesterday 00:00 and today 00:00 (midnight rollover).
#   CPU/JVM/Shards/KNN Maximum; FreeStorageSpace Minimum.
# DomainRequests / Nodes (tailQueries → same [now-24h, now) window as MemDB).
# redshift-oversized (loadRedshiftOversized → readStatMetrics completeDays):
#   same UTC-day window as OpenSearch sizing. CPU Maximum per NodeID; disk
#   Maximum. DatabaseConnections (tail) needs a non-zero Sum so oversized does
#   not yield to idle-redshift.
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

(output, region, mdb_name, mdb_node, os_name, os_account, rs_id) = sys.argv[1:]
now = datetime.now(timezone.utc)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
yesterday = midnight - timedelta(days=1)
# Keep every point ≥2h inside the rolling 24h window on both sides.
mdb_at = now - timedelta(hours=12)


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


mdb_dims = [("ClusterName", mdb_name), ("NodeName", mdb_node)]
write_batches(
    "mdb",
    [
        point("CPUUtilization", 1.0, mdb_at, mdb_dims),
        point("CurrConnections", 2.0, mdb_at, mdb_dims),
    ],
)

os_dims = [("ClientId", os_account), ("DomainName", os_name)]
os_points = []
# completeDays: moto GetMetricData returns period-start (UTC midnight) stamps.
for day in (yesterday, midnight):
    os_points.extend(
        [
            point("CPUUtilization", 10.0, day, os_dims),
            point("JVMMemoryPressure", 20.0, day, os_dims),
            point("FreeStorageSpace", 80000.0, day, os_dims),
            point("Shards.active", 10.0, day, os_dims),
            point("KNNGraphMemoryUsagePercentage", 0.0, day, os_dims),
        ]
    )
# Tail window (last 24h): Nodes reporting + positive requests (not idle).
os_points.append(point("Nodes", 2.0, mdb_at, os_dims))
os_points.append(point("OpenSearchRequests", 100.0, mdb_at, os_dims))
write_batches("os", os_points)

rs_points = []
for day in (yesterday, midnight):
    rs_points.append(point("CPUUtilization", 10.0, day, [("ClusterIdentifier", rs_id), ("NodeID", "Leader")]))
    for i in range(4):
        node = f"Compute-{i}"
        rs_points.append(point("CPUUtilization", 10.0, day, [("ClusterIdentifier", rs_id), ("NodeID", node)]))
        rs_points.append(point("PercentageDiskSpaceUsed", 20.0, day, [("ClusterIdentifier", rs_id), ("NodeID", node)]))
rs_points.append(point("DatabaseConnections", 5.0, mdb_at, [("ClusterIdentifier", rs_id)]))
write_batches("rs", rs_points)
PY

  for batch in "$dir"/mdb-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/MemoryDB --metric-data "file://$batch"
  done
  for batch in "$dir"/os-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/ES --metric-data "file://$batch"
  done
  for batch in "$dir"/rs-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/Redshift --metric-data "file://$batch"
  done

  scan_pro29o before

  p29 memorydb tag-resource --resource-arn "$mdb_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 opensearch add-tags --arn "$os_arn" --tag-list Key=costhound-e2e,Value=partial > /dev/null
  p29 redshift create-tags --resource-name "$rs_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 emr add-tags --resource-id "$emr_id" --tags costhound-e2e=partial > /dev/null
  scan_pro29o partial

  # idle-memorydb Fix (idle_memorydb.go): commented delete-cluster (keep snapshot).
  p29 memorydb delete-cluster --cluster-name "$mdb_name" --final-snapshot-name "${mdb_name}-final" > /dev/null

  # opensearch-oversized Fix: resize data nodes to target (ledger books only when
  # openSearchResizeVerified sees target_type; delete alone does not book —
  # diff_pro.go Compare requires resized[parkKey]).
  p29 opensearch update-domain-config --domain-name "$os_name" \
    --cluster-config InstanceType=m6g.large.search,InstanceCount=2,DedicatedMasterEnabled=false,WarmEnabled=false,ZoneAwarenessEnabled=false > /dev/null

  # redshift-oversized Fix: resize to target_nodes × target_type (AtMostRedshiftResize).
  p29 redshift modify-cluster --cluster-identifier "$rs_id" --node-type ra3.xlplus --number-of-nodes 3 > /dev/null

  # emr-no-auto-termination Fix (emr_auto_term_pro.go): put-auto-termination-policy.
  # Moto 5.2.5 has no Put/GetAutoTerminationPolicy: e2e-moto.sh shim (pro29o only).
  p29 emr put-auto-termination-policy --cluster-id "$emr_id" --auto-termination-policy IdleTimeout=3600 > /dev/null

  scan_pro29o fixed

  python3 - "$dir" "$region" "$mdb_name" "$mdb_arn" "$mdb_node" "$os_name" "$os_arn" "$rs_id" "$rs_arn" "$emr_id" "$emr_name" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    output,
    region,
    mdb_name,
    mdb_arn,
    mdb_node,
    os_name,
    os_arn,
    rs_id,
    rs_arn,
    emr_id,
    emr_name,
) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# AmazonMemoryDB NodeUsage:db.t4g.small (Redis path; moto omits Engine).
# Live us-east-1 Price List, checked 2026-11-30: $0.048 a node-hour (Valkey is $0.0336).
MDB_HOUR = 0.048
MDB_NODES = 1
# AmazonES ESInstance:m6g.xlarge / m6g.large (live us-east-1 list, checked 2026-11-30: $0.256 and $0.128 an hour).
OS_XL = 0.256
OS_L = 0.128
OS_NODES = 2
# AmazonRedshift Node:ra3.xlplus (redshift_sizing_pro_test.go / offer 20260911124505).
# Live us-east-1 list, checked 2026-11-30.
RS_HOUR = 1.086
RS_BEFORE_NODES = 4
RS_AFTER_NODES = 3


def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} parked={run.get('parked', [])} "
        f"pending_opensearch={run.get('pending_opensearch_resizes', [])} "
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

mdb_amt = MDB_HOUR * MDB_NODES * HOURS
os_amt = (OS_XL - OS_L) * OS_NODES * HOURS
rs_amt = RS_HOUR * (RS_BEFORE_NODES - RS_AFTER_NODES) * HOURS

checks = {}

orig_mdb = one(before, "idle-memorydb", mdb_name)
checks["idle-memorydb"] = (mdb_name, orig_mdb)
if not orig_mdb.get("priced") or not math.isclose(orig_mdb.get("monthly_usd", 0), mdb_amt, abs_tol=0.08):
    fail(f"idle-memorydb amount want {mdb_amt:.4f} got {orig_mdb.get('monthly_usd')}", before)
for k, v in {"cluster": mdb_name, "arn": mdb_arn, "node_type": "db.t4g.small", "nodes": "1", "window_days": "1"}.items():
    if orig_mdb.get("facts", {}).get(k) != v:
        fail(f"idle-memorydb fact {k} want {v!r} got {orig_mdb.get('facts', {}).get(k)!r}", before)

orig_os = one(before, "opensearch-oversized", os_arn)
checks["opensearch-oversized"] = (os_arn, orig_os)
if not orig_os.get("priced") or not math.isclose(orig_os.get("monthly_usd", 0), os_amt, abs_tol=0.08):
    fail(f"opensearch-oversized amount want {os_amt:.4f} got {orig_os.get('monthly_usd')}", before)
for k, v in {
    "arn": os_arn,
    "instance_type": "m6g.xlarge.search",
    "target_type": "m6g.large.search",
    "nodes": "2",
    "target_nodes": "2",
}.items():
    if orig_os.get("facts", {}).get(k) != v:
        fail(f"opensearch-oversized fact {k} want {v!r} got {orig_os.get('facts', {}).get(k)!r}", before)

orig_rs = one(before, "redshift-oversized", rs_arn)
checks["redshift-oversized"] = (rs_arn, orig_rs)
if not orig_rs.get("priced") or not math.isclose(orig_rs.get("monthly_usd", 0), rs_amt, abs_tol=0.08):
    fail(f"redshift-oversized amount want {rs_amt:.4f} got {orig_rs.get('monthly_usd')}", before)
for k, v in {
    "arn": rs_arn,
    "node_type": "ra3.xlplus",
    "nodes": "4",
    "target_type": "ra3.xlplus",
    "target_nodes": "3",
}.items():
    if orig_rs.get("facts", {}).get(k) != v:
        fail(f"redshift-oversized fact {k} want {v!r} got {orig_rs.get('facts', {}).get(k)!r}", before)

emr_key = emr_id
orig_emr = one(before, "emr-no-auto-termination", emr_key)
checks["emr-no-auto-termination"] = (emr_key, orig_emr)
# Unpriced by design: checks/pricing.go pricingMode["emr-no-auto-termination"]=PriceUnpriced
# and EMRNoAutoTermination sets Priced: false (future idle hours unknown).
if orig_emr.get("priced") or orig_emr.get("monthly_usd"):
    fail(f"emr-no-auto-termination must be unpriced: {orig_emr}", before)
for k, v in {"cluster": emr_id, "name": emr_name, "release": "emr-7.0.0"}.items():
    if orig_emr.get("facts", {}).get(k) != v:
        fail(f"emr-no-auto-termination fact {k} want {v!r} got {orig_emr.get('facts', {}).get(k)!r}", before)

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

# ledger_pro.go:158 — only priced findings with monthly_usd>0 book.
priced = ("idle-memorydb", "opensearch-oversized", "redshift-oversized")
entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") in priced}
if set(booked) != set(priced):
    fail(f"ledger: want {set(priced)} got {set(booked)}", fixed)
for check, e in booked.items():
    f = checks[check][1]
    if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (f.get("id"), f.get("resource"), f.get("monthly_usd")):
        fail(f"ledger mismatch {check}: {e} vs {f}", fixed)
# emr-no-auto-termination must not book (unpriced): ledger_pro.go:158
if any(e.get("check") == "emr-no-auto-termination" for e in entries):
    fail("ledger must not book unpriced emr-no-auto-termination", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != len(priced):
    fail(f"fixed: ledger must book {len(priced)} priced fixes", fixed)

print(
    "E2E PASS (pro 11-29o): idle-memorydb, opensearch-oversized, redshift-oversized, emr-no-auto-termination"
)
PY
)
