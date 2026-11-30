# Sourced by e2e-moto.sh after e2e-pro29l.sh. Pro checks: idle-mq, idle-msk,
# idle-dax, redshift-orphan-snapshot.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29m.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29m() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29m'
  # Own CIDRs (29l uses 10.51-10.52): MQ 10.53, MSK 10.54, Redshift 10.55.
  mq_vpc=$(p29 ec2 create-vpc --cidr-block 10.53.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29m-mq-vpc},{Key=e2e-fixture,Value=pro29m}]" \
    --query Vpc.VpcId)
  mq_sub=$(p29 ec2 create-subnet --vpc-id "$mq_vpc" --cidr-block 10.53.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29m-mq-sub},{Key=e2e-fixture,Value=pro29m}]" \
    --query Subnet.SubnetId)
  mq_sg=$(p29 ec2 create-security-group --group-name e2e-pro29m-mq-sg --description e2e-pro29m-mq \
    --vpc-id "$mq_vpc" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=e2e-fixture,Value=pro29m}]" \
    --query GroupId)

  # idle-mq: RabbitMQ SINGLE_INSTANCE so metrics use Broker=<name> (mq_pro.go).
  # Conditions that return nothing: Usage nil; IdleDays==0 (not Running, too young,
  # incomplete daily Maximum coverage, or any activity metric >0); ClusterMultiAz
  # ActiveMQ-only path is unused here. No other check owns MQ brokers.
  mq_name=e2e-pro29m-mq
  mq_arn=$(p29 mq create-broker --broker-name "$mq_name" --engine-type RABBITMQ \
    --engine-version 3.13 --host-instance-type mq.m7g.large \
    --deployment-mode SINGLE_INSTANCE --publicly-accessible \
    --users "Username=e2e,Password=e2e-mq-pwd-1" \
    --subnet-ids "$mq_sub" --security-groups "$mq_sg" \
    --tags e2e-fixture=pro29m --query BrokerArn)
  mq_id=$(p29 mq list-brokers --query "BrokerSummaries[?BrokerName=='$mq_name'].BrokerId | [0]")

  # idle-msk: ACTIVE provisioned cluster, every broker reporting CpuIdle, KafkaTraffic
  # present and 0, age >= usage-days. kafka-on-ec2 yields to MSKIdleOwned.
  # Plant CpuIdle only (absent Sum traffic series → 0); no BytesIn Average for option.
  msk_vpc=$(p29 ec2 create-vpc --cidr-block 10.54.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29m-msk-vpc},{Key=e2e-fixture,Value=pro29m}]" \
    --query Vpc.VpcId)
  msk_suba=$(p29 ec2 create-subnet --vpc-id "$msk_vpc" --cidr-block 10.54.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29m-msk-a},{Key=e2e-fixture,Value=pro29m}]" \
    --query Subnet.SubnetId)
  msk_subb=$(p29 ec2 create-subnet --vpc-id "$msk_vpc" --cidr-block 10.54.2.0/24 --availability-zone "${region}b" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29m-msk-b},{Key=e2e-fixture,Value=pro29m}]" \
    --query Subnet.SubnetId)
  msk_name=e2e-pro29m-msk
  msk_arn=$(p29 kafka create-cluster --cluster-name "$msk_name" --kafka-version 2.8.1 \
    --number-of-broker-nodes 2 \
    --broker-node-group-info "InstanceType=kafka.m5.large,ClientSubnets=$msk_suba,$msk_subb,StorageInfo={EbsStorageInfo={VolumeSize=100}}" \
    --tags e2e-fixture=pro29m --query ClusterArn)
  msk_ver=$(p29 kafka describe-cluster --cluster-arn "$msk_arn" --query 'ClusterInfo.CurrentVersion')

  # idle-dax: Status available, DAXLooksIdle (TotalRequestCount Sum 0 every full UTC
  # day in the window + reporting). No other check owns DAX.
  dax_role=$(p29 iam create-role --role-name e2e-pro29m-dax-role --tags "$tag" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"dax.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
    --query Role.Arn)
  dax_name=e2e-pro29m-dax
  p29 dax create-cluster --cluster-name "$dax_name" --node-type dax.r5.large \
    --replication-factor 1 --iam-role-arn "$dax_role" \
    --tags Key=e2e-fixture,Value=pro29m > /dev/null
  # Moto keeps a new cluster "creating" until the fourth DescribeClusters (ManagedState);
  # the loader skips clusters that aren't available, so describe until it is.
  dax_status=
  for _ in 1 2 3 4 5 6 7 8; do
    dax_status=$(p29 dax describe-clusters --cluster-names "$dax_name" --query 'Clusters[0].Status')
    [ "$dax_status" = available ] && break
  done
  [ "$dax_status" = available ] || { echo "pro 11-29m: DAX cluster stuck in $dax_status" >&2; exit 1; }
  dax_arn=$(p29 dax describe-clusters --cluster-names "$dax_name" --query 'Clusters[0].ClusterArn')

  # redshift-orphan-snapshot: manual available snapshot, owner=account, source cluster
  # gone, Created before now-30d, GiB>0. Create→snapshot→delete cluster before scan
  # so idle-redshift never sees the source.
  rs_vpc=$(p29 ec2 create-vpc --cidr-block 10.55.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29m-rs-vpc},{Key=e2e-fixture,Value=pro29m}]" \
    --query Vpc.VpcId)
  rs_sub=$(p29 ec2 create-subnet --vpc-id "$rs_vpc" --cidr-block 10.55.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29m-rs-sub},{Key=e2e-fixture,Value=pro29m}]" \
    --query Subnet.SubnetId)
  p29 redshift create-cluster-subnet-group --cluster-subnet-group-name e2e-pro29m-rs-subg \
    --description e2e-pro29m --subnet-ids "$rs_sub" --tags "$tag" > /dev/null
  rs_src=e2e-pro29m-rs-src
  rs_snap=e2e-pro29m-rs-snap
  p29 redshift create-cluster --cluster-identifier "$rs_src" --node-type dc2.large \
    --master-username e2e --master-user-password e2e-rs-pwd-1 --cluster-type single-node \
    --cluster-subnet-group-name e2e-pro29m-rs-subg --tags "$tag" > /dev/null
  p29 redshift create-cluster-snapshot --cluster-identifier "$rs_src" \
    --snapshot-identifier "$rs_snap" --tags "$tag" > /dev/null
  p29 redshift delete-cluster --cluster-identifier "$rs_src" --skip-final-cluster-snapshot > /dev/null
  # Moto's Snapshot model has no SnapshotArn; the pro29m init shim plants one.
  rs_arn="arn:aws:redshift:${region}:123456789012:snapshot:${rs_src}/${rs_snap}"

  python3 - "$dir" "$region" "$mq_name" "$msk_name" "$dax_name" <<'PY'
# Metric windows:
# idle-mq (mq_pro.go → readMetricWindow): days=max(usageDays,14)=14,
#   [today 00:00 UTC - 14d, now), Period 86400, Maximum, requireDays every day.
#   With -usage-days 0 that is 14 whole UTC days plus today's partial day → plant
#   one Maximum=0 at each midnight from start through today (exactly wantDays).
#   RabbitMQ SINGLE_INSTANCE metrics on Broker=<name>.
# idle-msk CpuIdle (tail.go → statMetrics): [now-max(days,1)*24h, now), Period
#   86400. With -usage-days 0 that is the last 24 hours from the scan. Plant one
#   CpuIdle per broker; plant nothing for MessagesIn/BytesIn/BytesOut (absent
#   Sum → 0; a zero point would also work but absent matches "idle = no data").
# idle-dax (loadProxyDAXMetrics → readStatMetrics completeDays): end=today 00:00
#   UTC, start=end-1d, Period 86400 Sum. Plant one TotalRequestCount=0 at
#   yesterday 00:00 UTC (completeDays needs the point; absent fails coverage).
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

(output, region, mq_name, msk_name, dax_name) = sys.argv[1:]
now = datetime.now(timezone.utc)
in_win = now - timedelta(hours=14)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
mq_days = 14
mq_start = midnight - timedelta(days=mq_days)
mq_want = int((now - mq_start).total_seconds() // 86400)
if now != midnight:
    mq_want += 1
dax_day = midnight - timedelta(days=1)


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


# Idle MQ: zero Maximum every required UTC day for each RabbitMQ activity metric.
mq_metrics = (
    "ConnectionCount",
    "ConsumerCount",
    "MessageCount",
    "PublishRate",
    "AckRate",
)
mq_pts = []
for i in range(mq_want):
    at = mq_start + timedelta(days=i)
    for metric in mq_metrics:
        mq_pts.append(point(metric, 0.0, at, [("Broker", mq_name)]))
write_batches("mq", mq_pts)

# Idle MSK: CpuIdle proof only (brokers 1 and 2 from the ListNodes shim).
write_batches(
    "msk",
    [
        point("CpuIdle", 99.0, in_win, [("Cluster Name", msk_name), ("Broker ID", "1")]),
        point("CpuIdle", 99.0, in_win, [("Cluster Name", msk_name), ("Broker ID", "2")]),
    ],
)

# Idle DAX: one zero Sum on yesterday's UTC day.
write_batches(
    "dax",
    [point("TotalRequestCount", 0.0, dax_day, [("ClusterId", dax_name)])],
)
PY

  for batch in "$dir"/mq-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/AmazonMQ --metric-data "file://$batch"
  done
  for batch in "$dir"/msk-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/Kafka --metric-data "file://$batch"
  done
  for batch in "$dir"/dax-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/DAX --metric-data "file://$batch"
  done

  scan_pro29m before

  p29 mq create-tags --resource-arn "$mq_arn" --tags costhound-e2e=partial > /dev/null
  p29 kafka tag-resource --resource-arn "$msk_arn" --tags costhound-e2e=partial > /dev/null
  p29 dax tag-resource --resource-name "$dax_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 redshift create-tags --resource-name "$rs_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  scan_pro29m partial

  # idle-mq Fix (mq_pro.go): comment-only confirm/delete advice — no aws line.
  # Delete the broker (the natural fix) so the finding clears and the ledger books.
  p29 mq delete-broker --broker-id "$mq_id" > /dev/null

  # idle-msk Fix (tail.go): commented aws kafka delete-cluster.
  p29 kafka delete-cluster --cluster-arn "$msk_arn" --current-version "$msk_ver" > /dev/null

  # idle-dax Fix (round_p_pro.go): commented aws dax delete-cluster.
  p29 dax delete-cluster --cluster-name "$dax_name" > /dev/null
  # Moto: when a deleting cluster reaches "deleted" during an unnamed DescribeClusters,
  # that call raises ClusterNotFoundFault (real AWS lists the clusters left), so the
  # scan would log dax:DescribeClusters as unread. Describe it by name until moto drops it.
  for _ in 1 2 3 4 5 6 7 8; do
    p29 dax describe-clusters --cluster-names "$dax_name" > /dev/null 2>&1 || break
  done
  p29 dax describe-clusters > /dev/null || { echo "pro 11-29m: DAX DescribeClusters still fails after the delete" >&2; exit 1; }

  # redshift-orphan-snapshot Fix (round_p_pro.go): commented aws redshift delete-cluster-snapshot.
  p29 redshift delete-cluster-snapshot --snapshot-identifier "$rs_snap" > /dev/null

  scan_pro29m fixed

  python3 - "$dir" "$region" "$mq_name" "$mq_id" "$msk_name" "$msk_arn" "$dax_name" "$dax_arn" "$rs_snap" "$rs_src" "$rs_arn" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    output,
    region,
    mq_name,
    mq_id,
    msk_name,
    msk_arn,
    dax_name,
    dax_arn,
    rs_snap,
    rs_src,
    rs_arn,
) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# AmazonMQ CreateBroker:0001 RabbitMQ Single-AZ m7g.large (live us-east-1 list, checked 2026-11-30)
# (same figure as mq_pro_test.go Single-AZ row, 2026-11-23 fixture).
MQ_HOUR = 0.2734
# AmazonMSK USE1-Kafka.m5.large + Kafka.Storage.GP2 (live us-east-1 list, checked 2026-11-30)
# (broker 0.21 from checks/tail_test.go fixture; storage = pricing.MSKStorageGBMonth).
MSK_HOUR = 0.21
MSK_GB = 0.10
MSK_BROKERS = 2
MSK_GIB = 100
# AmazonDAX NodeUsage:dax.r5.large (live us-east-1 list, checked 2026-11-30)
# (0.255 from inventory/round_p_pro_test.go).
DAX_HOUR = 0.255
DAX_NODES = 1
# AmazonRedshift first-tier Redshift:PaidSnapshots (live us-east-1 list, checked 2026-11-30)
# (0.023 from inventory/round_p_pro_test.go); shim plants 10240 MB = 10 GiB.
RS_GB = 0.023
RS_GIB = 10.0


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

mq_key = mq_id
msk_key = msk_name
dax_key = dax_arn or dax_name
rs_key = rs_arn or rs_snap

mq_amt = MQ_HOUR * HOURS
msk_amt = MSK_BROKERS * MSK_HOUR * HOURS + MSK_BROKERS * MSK_GIB * MSK_GB
dax_amt = DAX_HOUR * DAX_NODES * HOURS
rs_amt = RS_GIB * RS_GB

checks = {}

orig_mq = one(before, "idle-mq", mq_key)
checks["idle-mq"] = (mq_key, orig_mq)
if not orig_mq.get("priced") or not math.isclose(orig_mq.get("monthly_usd", 0), mq_amt, abs_tol=0.08):
    fail(f"idle-mq amount want {mq_amt:.4f} got {orig_mq.get('monthly_usd')}", before)
if mq_id not in (orig_mq.get("facts", {}).get("arn") or ""):
    fail(f"idle-mq fact arn missing id {mq_id!r}: {orig_mq.get('facts', {}).get('arn')!r}", before)
for k, v in {
    "instance_type": "mq.m7g.large",
    "engine": "RABBITMQ",
    "mode": "SINGLE_INSTANCE",
    "window_days": "14",
}.items():
    if orig_mq.get("facts", {}).get(k) != v:
        fail(f"idle-mq fact {k} want {v!r} got {orig_mq.get('facts', {}).get(k)!r}", before)

orig_msk = one(before, "idle-msk", msk_key)
checks["idle-msk"] = (msk_key, orig_msk)
if not orig_msk.get("priced") or not math.isclose(orig_msk.get("monthly_usd", 0), msk_amt, abs_tol=0.08):
    fail(f"idle-msk amount want {msk_amt:.4f} got {orig_msk.get('monthly_usd')}", before)
for k, v in {
    "cluster": msk_name,
    "cluster_arn": msk_arn,
    "brokers": str(MSK_BROKERS),
    "instance_type": "kafka.m5.large",
    "window_days": "1",
}.items():
    if orig_msk.get("facts", {}).get(k) != v:
        fail(f"idle-msk fact {k} want {v!r} got {orig_msk.get('facts', {}).get(k)!r}", before)

orig_dax = one(before, "idle-dax", dax_key)
checks["idle-dax"] = (dax_key, orig_dax)
if not orig_dax.get("priced") or not math.isclose(orig_dax.get("monthly_usd", 0), dax_amt, abs_tol=0.08):
    fail(f"idle-dax amount want {dax_amt:.4f} got {orig_dax.get('monthly_usd')}", before)
for k, v in {
    "cluster": dax_name,
    "arn": dax_arn,
    "nodes": str(DAX_NODES),
    "node_type": "dax.r5.large",
    "window_days": "1",
}.items():
    if orig_dax.get("facts", {}).get(k) != v:
        fail(f"idle-dax fact {k} want {v!r} got {orig_dax.get('facts', {}).get(k)!r}", before)

orig_rs = one(before, "redshift-orphan-snapshot", rs_key)
checks["redshift-orphan-snapshot"] = (rs_key, orig_rs)
if not orig_rs.get("priced") or not math.isclose(orig_rs.get("monthly_usd", 0), rs_amt, abs_tol=0.08):
    fail(f"redshift-orphan-snapshot amount want {rs_amt:.4f} got {orig_rs.get('monthly_usd')}", before)
for k, v in {
    "snapshot": rs_snap,
    "source": rs_src,
    "gib": f"{RS_GIB:.2f}",
}.items():
    if orig_rs.get("facts", {}).get(k) != v:
        fail(f"redshift-orphan-snapshot fact {k} want {v!r} got {orig_rs.get('facts', {}).get(k)!r}", before)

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

priced = ("idle-mq", "idle-msk", "idle-dax", "redshift-orphan-snapshot")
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
    "E2E PASS (pro 11-29m): idle-mq, idle-msk, idle-dax, redshift-orphan-snapshot"
)
PY
)
