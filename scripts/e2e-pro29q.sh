# Sourced by e2e-moto.sh after e2e-pro29o.sh. Pro checks: dynamodb-autoscaling-floor,
# dynamodb-stale-ondemand, custom-metrics, ebs-provisioned-performance.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29q.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29q() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29q'
  # Own CIDR (29n–29p use 10.56–10.65; 29o MemoryDB/Redshift/EMR 10.58–10.60).
  vpc=$(p29 ec2 create-vpc --cidr-block 10.66.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29q-vpc},{Key=e2e-fixture,Value=pro29q}]" \
    --query Vpc.VpcId)
  sub=$(p29 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.66.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29q-sub},{Key=e2e-fixture,Value=pro29q}]" \
    --query Subnet.SubnetId)

  # dynamodb-autoscaling-floor (ddb_autoscaling_floor_pro.go): Usage + DDBAutoscale;
  # all four RCU/WCU (+IA) prices >0; table provisioned ACTIVE not global, Created
  # before the 14 UTC-day window, STANDARD, ScaleTargets with TargetTracking 20–90%;
  # NeedFloor < Min, HoursAtFloor >0; not paidIdleTable (plant TableActivity);
  # MonthlyUSD >= $10. idle-dynamodb stays clear with activity. Moto DescribeTable
  # shim backdates e2e-pro29q-floor only.
  floor_tb=e2e-pro29q-floor
  p29 dynamodb create-table --table-name "$floor_tb" \
    --attribute-definitions AttributeName=id,AttributeType=S --key-schema AttributeName=id,KeyType=HASH \
    --provisioned-throughput ReadCapacityUnits=1000,WriteCapacityUnits=50 \
    --tags "$tag" > /dev/null
  p29 application-autoscaling register-scalable-target --service-namespace dynamodb \
    --resource-id "table/$floor_tb" --scalable-dimension dynamodb:table:ReadCapacityUnits \
    --min-capacity 1000 --max-capacity 4000 > /dev/null
  p29 application-autoscaling put-scaling-policy --service-namespace dynamodb \
    --resource-id "table/$floor_tb" --scalable-dimension dynamodb:table:ReadCapacityUnits \
    --policy-name e2e-pro29q-floor-read --policy-type TargetTrackingScaling \
    --target-tracking-scaling-policy-configuration \
    '{"TargetValue":70.0,"PredefinedMetricSpecification":{"PredefinedMetricType":"DynamoDBReadCapacityUtilization"}}' > /dev/null

  # dynamodb-stale-ondemand (ddb_stale_pro.go): on-demand ACTIVE, Created before the
  # fixed 90 UTC-day window, DDBStaleActivity known and 0 (plant nothing — absent
  # complete series is zero). Priced when TableSizeBytes>0 and TimedStorage rate>0
  # (DescribeTable shim sets 10 GiB). Yields to nothing else: idle-dynamodb is
  # provisioned-only; ondemand-steady needs act>0; table-class skips zero-activity.
  stale_tb=e2e-pro29q-stale
  p29 dynamodb create-table --table-name "$stale_tb" --billing-mode PAY_PER_REQUEST \
    --attribute-definitions AttributeName=id,AttributeType=S --key-schema AttributeName=id,KeyType=HASH \
    --tags "$tag" > /dev/null

  # custom-metrics (paid.go): CustomMetrics map non-empty; namespace count >=100
  # (minCustomMetrics). Unpriced / no MonthlyUSD / no Fix lines by design
  # (pricing.go PriceCostOnly; ledger_pro.go:158 skips). Control table
  # e2e-pro29q-cm keeps ListMetrics returning the planted e2e-pro29q-app series
  # (CloudWatch has no DeleteMetric; e2e-moto.sh hides them when the table is gone).
  cm_tb=e2e-pro29q-cm
  cm_ns=e2e-pro29q-app
  cm_count=120
  p29 dynamodb create-table --table-name "$cm_tb" --billing-mode PAY_PER_REQUEST \
    --attribute-definitions AttributeName=id,AttributeType=S --key-schema AttributeName=id,KeyType=HASH \
    --tags "$tag" > /dev/null

  # ebs-provisioned-performance (ebs_provisioned_performance_pro.go):
  # EBSPerformanceCandidate — in-use, single attach, age>=14d (DescribeVolumes shim),
  # gp3 over free IOPS/throughput; not idleEBS (plant ops>0), not stopped host,
  # not piops-to-gp3. Peak from complete UTC days; exceeded Sums 0; saving>=$5.
  # Host: gp3 root so no gp2-to-gp3; running so not unattached-volume.
  ami=$(p29 ec2 describe-images --owners amazon --query "Images[?Platform!='windows'] | [0].ImageId")
  ami_root=$(p29 ec2 describe-images --image-ids "$ami" --query 'Images[0].RootDeviceName')
  perf_host=$(p29 ec2 run-instances --image-id "$ami" --instance-type t3.micro --count 1 \
    --block-device-mappings "[{\"DeviceName\":\"$ami_root\",\"Ebs\":{\"VolumeType\":\"gp3\",\"VolumeSize\":8,\"DeleteOnTermination\":true}}]" \
    --subnet-id "$sub" --no-associate-public-ip-address \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29q-perf},{Key=e2e-fixture,Value=pro29q}]" \
    --query 'Instances[0].InstanceId')
  perf_vol=$(p29 ec2 create-volume --availability-zone "${region}a" --size 100 --volume-type gp3 \
    --iops 8000 --throughput 500 \
    --tag-specifications "ResourceType=volume,Tags=[{Key=Name,Value=e2e-pro29q-perf-data},{Key=e2e-fixture,Value=pro29q}]" \
    --query VolumeId)
  p29 ec2 attach-volume --volume-id "$perf_vol" --instance-id "$perf_host" --device /dev/sdf > /dev/null

  python3 - "$dir" "$region" "$floor_tb" "$stale_tb" "$cm_ns" "$cm_count" "$perf_vol" <<'PY'
# Metric windows:
# dynamodb-autoscaling-floor (loadDDBAutoscalingFloor):
#   end=today 00:00 UTC; consumed spanSeries period 60 Sum over [end-14d, end);
#   provisioned strictPeriodSeries period 3600 Maximum, need 336 hours.
#   Plant one consumed Sum=12000 and one provisioned Maximum=1000 per hour.
#   TableActivity (usage.go tail, provisioned only): [now-24h, now) Sum — one ping.
# dynamodb-stale-ondemand (loadDDBStaleActivity):
#   [DDBStaleWindowStart=today00UTC-90d, now); plant NOTHING (idle ⇒ absent=0).
# custom-metrics (countCustomMetrics): ListMetrics RecentlyActive=PT3H (shim
#   ignores the filter); one PutMetricData per metric name is enough.
# ebs-provisioned-performance (loadEBSPerformance → readStatMetrics completeDays):
#   end=today 00:00 UTC, start=end-1d with -usage-days 0; Period 86400.
#   VolumeAvgIOPS/Throughput Maximum; ExceededChecks Sum (==0). Also plant
#   VolumeRead/WriteOps in the tail 24h window so idle-attached-ebs stays clear.
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

(output, region, floor_tb, stale_tb, cm_ns, cm_count_s, perf_vol) = sys.argv[1:]
cm_count = int(cm_count_s)
now = datetime.now(timezone.utc)
end = now.replace(hour=0, minute=0, second=0, microsecond=0)
if end == now:
    end -= timedelta(days=1)
floor_start = end - timedelta(days=14)
cons_min, prov_max = 12000.0, 1000.0
# Keep every point ≥2h inside the rolling 24h window on both sides.
ping_at = now - timedelta(hours=12)
perf_day = end - timedelta(days=1)


def point(metric, value, at, **dims):
    return {
        "MetricName": metric,
        "Value": value,
        "Timestamp": at.isoformat(),
        "Dimensions": [{"Name": k, "Value": v} for k, v in dims.items()],
    }


def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i : i + 250]))


prov_pts, cons_pts = [], []
h = 0
while True:
    at = floor_start + timedelta(hours=h)
    if not at < end:
        break
    prov_pts.append(point("ProvisionedReadCapacityUnits", prov_max, at, TableName=floor_tb))
    cons_pts.append(point("ConsumedReadCapacityUnits", cons_min, at, TableName=floor_tb))
    h += 1
write_batches("ddb-floor-prov", prov_pts)
write_batches("ddb-floor-cons", cons_pts)

# TableActivity ping so paidIdleTable / idle-dynamodb stay clear.
write_batches(
    "ddb-act",
    [
        point("ConsumedReadCapacityUnits", 1.0, ping_at, TableName=floor_tb),
        point("ConsumedWriteCapacityUnits", 1.0, ping_at, TableName=floor_tb),
    ],
)

# custom-metrics: 120 distinct metric names in e2e-pro29q-app.
cm_pts = [point(f"m{i}", 1.0, ping_at) for i in range(cm_count)]
write_batches("cm", cm_pts)

# EBS: one point per metric on perf_day (yesterday 00:00 UTC; end is exclusive).
# Ops in the tail 24h window so idle-attached-ebs stays clear.
ebs_pts = [
    point("VolumeAvgIOPS", 2101.0, perf_day, VolumeId=perf_vol),
    point("VolumeAvgThroughput", 180.0 * 1024.0, perf_day, VolumeId=perf_vol),
    point("VolumeIOPSExceededCheck", 0.0, perf_day, VolumeId=perf_vol),
    point("VolumeThroughputExceededCheck", 0.0, perf_day, VolumeId=perf_vol),
    point("VolumeIdleTime", 60.0, ping_at, VolumeId=perf_vol),
    point("VolumeReadOps", 50.0, ping_at, VolumeId=perf_vol),
    point("VolumeWriteOps", 50.0, ping_at, VolumeId=perf_vol),
]
write_batches("ebs", ebs_pts)
PY

  for batch in "$dir"/ddb-floor-prov-*.json "$dir"/ddb-floor-cons-*.json "$dir"/ddb-act-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/DynamoDB --metric-data "file://$batch"
  done
  for batch in "$dir"/cm-*.json; do
    p29 cloudwatch put-metric-data --namespace "$cm_ns" --metric-data "file://$batch"
  done
  for batch in "$dir"/ebs-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/EBS --metric-data "file://$batch"
  done

  scan_pro29q before

  p29 dynamodb tag-resource --resource-arn "arn:aws:dynamodb:${region}:123456789012:table/${floor_tb}" \
    --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 dynamodb tag-resource --resource-arn "arn:aws:dynamodb:${region}:123456789012:table/${stale_tb}" \
    --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 dynamodb tag-resource --resource-arn "arn:aws:dynamodb:${region}:123456789012:table/${cm_tb}" \
    --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 ec2 create-tags --resources "$perf_vol" "$perf_host" --tags Key=costhound-e2e,Value=partial > /dev/null
  scan_pro29q partial

  # dynamodb-autoscaling-floor Fix: register-scalable-target --min-capacity NeedFloor.
  p29 application-autoscaling register-scalable-target --service-namespace dynamodb \
    --resource-id "table/$floor_tb" --scalable-dimension dynamodb:table:ReadCapacityUnits \
    --min-capacity 286 --max-capacity 4000 > /dev/null

  # dynamodb-stale-ondemand Fix: create-backup then delete-table (commented in check).
  p29 dynamodb create-backup --table-name "$stale_tb" --backup-name "${stale_tb}-costhound" > /dev/null 2>&1 || true
  p29 dynamodb delete-table --table-name "$stale_tb" > /dev/null

  # custom-metrics: no Fix lines (paid.go). Delete the control table so the
  # ListMetrics shim hides e2e-pro29q-app (CloudWatch has no DeleteMetric API).
  p29 dynamodb delete-table --table-name "$cm_tb" > /dev/null

  # ebs-provisioned-performance Fix: modify-volume to target_iops / target_throughput
  # (ledger books only when ebsPerformanceFixed sees those facts — report/ebs_performance_pro.go).
  target_iops=3100
  target_throughput=258
  p29 ec2 modify-volume --volume-id "$perf_vol" --iops "$target_iops" --throughput "$target_throughput" > /dev/null

  scan_pro29q fixed

  python3 - "$dir" "$region" "$floor_tb" "$stale_tb" "$cm_ns" "$cm_count" "$perf_vol" "$target_iops" "$target_throughput" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    output,
    region,
    floor_tb,
    stale_tb,
    cm_ns,
    cm_count_s,
    perf_vol,
    target_iops_s,
    target_throughput_s,
) = sys.argv[1:]
output = Path(output)
cm_count = int(cm_count_s)
target_iops, target_throughput = int(target_iops_s), int(target_throughput_s)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# AmazonDynamoDB us-east-1 rows from e2e-moto.sh (same as ddbTestPrices / 29e).
RCU_HOUR = 0.00013
STORAGE_GB = 0.25
# Built-in Default() EBS gp3 (pricing.go); Price List fake has no EBS storage rows.
GP3_GB, GP3_IOPS, GP3_THR = 0.08, 0.005, 0.04
GP3_FREE_IOPS, GP3_FREE_THR = 3000, 125


def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} parked={run.get('parked', [])} "
        f"pending_ebs_performance={run.get('pending_ebs_performance', [])} "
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


def ebs_gp3_monthly(size, iops, thr):
    cost = size * GP3_GB
    if iops > GP3_FREE_IOPS:
        cost += (iops - GP3_FREE_IOPS) * GP3_IOPS
    if thr > GP3_FREE_THR:
        cost += (thr - GP3_FREE_THR) * GP3_THR
    return cost


def custom_metrics_monthly(n):
    # pricing.CustomMetricsMonthly: $0.30 / $0.10 / $0.05 / $0.02 tiers.
    tiers = [(10000, 0.30), (250000, 0.10), (1000000, 0.05), (1 << 62, 0.02)]
    cost, prev = 0.0, 0
    for up, price in tiers:
        if n <= prev:
            break
        cost += (min(n, up) - prev) * price
        prev = up
    return cost


for run in (before, partial, fixed):
    if run.get("plan") != "team" or run.get("regions") != [region]:
        fail(f"plan/regions: {run.get('plan')} {run.get('regions')}", run)

# NeedFloor = ceil(200 / 0.70) = 286; HoursAtFloor = 336 ⇒ full month.
floor_amt = (1000 - 286) * RCU_HOUR * HOURS
stale_amt = 10.0 * STORAGE_GB
peak_iops, peak_thr = 2101.0, 180.0
iops, thr = 8000, 500
t_iops = int(min(iops, max(GP3_FREE_IOPS, math.ceil(peak_iops / 70.0) * 100)))
t_thr = int(min(thr, max(GP3_FREE_THR, math.ceil(peak_thr * 100 / 70.0))))
required = ((int(t_thr) * 4 + 99) // 100) * 100
t_iops = max(t_iops, min(required, iops))
perf_amt = max(ebs_gp3_monthly(100, iops, thr) - ebs_gp3_monthly(100, t_iops, t_thr), 5.0)
cm_cost = custom_metrics_monthly(cm_count)

checks = {}

orig_floor = one(before, "dynamodb-autoscaling-floor", floor_tb)
checks["dynamodb-autoscaling-floor"] = (floor_tb, orig_floor)
if not orig_floor.get("priced") or not math.isclose(orig_floor.get("monthly_usd", 0), floor_amt, abs_tol=0.08):
    fail(f"dynamodb-autoscaling-floor amount want {floor_amt:.4f} got {orig_floor.get('monthly_usd')}", before)
for k, v in {"table": floor_tb, "window_days": "14"}.items():
    if orig_floor.get("facts", {}).get(k) != v:
        fail(f"dynamodb-autoscaling-floor fact {k} want {v!r} got {orig_floor.get('facts', {}).get(k)!r}", before)

orig_stale = one(before, "dynamodb-stale-ondemand", stale_tb)
checks["dynamodb-stale-ondemand"] = (stale_tb, orig_stale)
if not orig_stale.get("priced") or not math.isclose(orig_stale.get("monthly_usd", 0), stale_amt, abs_tol=0.08):
    fail(f"dynamodb-stale-ondemand amount want {stale_amt:.4f} got {orig_stale.get('monthly_usd')}", before)
for k, v in {"table": stale_tb, "class": "STANDARD", "window_days": "90"}.items():
    if orig_stale.get("facts", {}).get(k) != v:
        fail(f"dynamodb-stale-ondemand fact {k} want {v!r} got {orig_stale.get('facts', {}).get(k)!r}", before)

# custom-metrics: PriceCostOnly — no MonthlyUSD / Priced (paid.go; pricing.go).
# Cost appears only in Detail via money(n * perMetric).
orig_cm = one(before, "custom-metrics", cm_ns)
checks["custom-metrics"] = (cm_ns, orig_cm)
if orig_cm.get("priced") or orig_cm.get("monthly_usd"):
    fail(f"custom-metrics must be unpriced (PriceCostOnly): {orig_cm}", before)
want_detail = f"{cm_count} custom metrics active, about ${cm_cost:.0f} a month"
if want_detail not in (orig_cm.get("detail") or ""):
    fail(f"custom-metrics detail want substring {want_detail!r} got {orig_cm.get('detail')!r}", before)

orig_perf = one(before, "ebs-provisioned-performance", perf_vol)
checks["ebs-provisioned-performance"] = (perf_vol, orig_perf)
if not orig_perf.get("priced") or not math.isclose(orig_perf.get("monthly_usd", 0), perf_amt, abs_tol=0.08):
    fail(f"ebs-provisioned-performance amount want {perf_amt:.4f} got {orig_perf.get('monthly_usd')}", before)
for k, v in {
    "volume": perf_vol,
    "type": "gp3",
    "iops": "8000",
    "target_iops": str(target_iops),
    "throughput": "500",
    "target_throughput": str(target_throughput),
}.items():
    if orig_perf.get("facts", {}).get(k) != v:
        fail(f"ebs-provisioned-performance fact {k} want {v!r} got {orig_perf.get('facts', {}).get(k)!r}", before)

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
priced = ("dynamodb-autoscaling-floor", "dynamodb-stale-ondemand", "ebs-provisioned-performance")
entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") in priced}
if set(booked) != set(priced):
    fail(f"ledger: want {set(priced)} got {set(booked)}", fixed)
for check, e in booked.items():
    f = checks[check][1]
    if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (f.get("id"), f.get("resource"), f.get("monthly_usd")):
        fail(f"ledger mismatch {check}: {e} vs {f}", fixed)
# custom-metrics must not book (unpriced PriceCostOnly): ledger_pro.go:158
if any(e.get("check") == "custom-metrics" for e in entries):
    fail("ledger must not book unpriced custom-metrics", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != len(priced):
    fail(f"fixed: ledger must book {len(priced)} priced fixes", fixed)

print(
    "E2E PASS (pro 11-29q): dynamodb-autoscaling-floor, dynamodb-stale-ondemand, custom-metrics, ebs-provisioned-performance"
)
PY
)
