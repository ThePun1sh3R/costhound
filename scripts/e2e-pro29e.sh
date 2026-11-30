# Sourced by e2e-moto.sh after e2e-pro29d.sh. Pro checks: dynamodb-ondemand-steady,
# dynamodb-table-class, dynamodb-autoscaling-floor, dynamodb-stale-ondemand.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29e.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29e() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  steady=e2e-pro29e-steady
  archive=e2e-pro29e-archive
  floor_tb=e2e-pro29e-floor
  stale_tb=e2e-pro29e-stale
  p29 dynamodb create-table --table-name "$steady" --billing-mode PAY_PER_REQUEST \
    --attribute-definitions AttributeName=id,AttributeType=S --key-schema AttributeName=id,KeyType=HASH \
    --tags Key=e2e-fixture,Value=pro29e > /dev/null
  p29 dynamodb create-table --table-name "$archive" --billing-mode PAY_PER_REQUEST \
    --attribute-definitions AttributeName=id,AttributeType=S --key-schema AttributeName=id,KeyType=HASH \
    --tags Key=e2e-fixture,Value=pro29e > /dev/null
  p29 dynamodb create-table --table-name "$stale_tb" --billing-mode PAY_PER_REQUEST \
    --attribute-definitions AttributeName=id,AttributeType=S --key-schema AttributeName=id,KeyType=HASH \
    --tags Key=e2e-fixture,Value=pro29e > /dev/null
  p29 dynamodb create-table --table-name "$floor_tb" \
    --attribute-definitions AttributeName=id,AttributeType=S --key-schema AttributeName=id,KeyType=HASH \
    --provisioned-throughput ReadCapacityUnits=1000,WriteCapacityUnits=50 \
    --tags Key=e2e-fixture,Value=pro29e > /dev/null
  p29 application-autoscaling register-scalable-target --service-namespace dynamodb \
    --resource-id "table/$floor_tb" --scalable-dimension dynamodb:table:ReadCapacityUnits \
    --min-capacity 1000 --max-capacity 4000 > /dev/null
  p29 application-autoscaling put-scaling-policy --service-namespace dynamodb \
    --resource-id "table/$floor_tb" --scalable-dimension dynamodb:table:ReadCapacityUnits \
    --policy-name e2e-pro29e-floor-read --policy-type TargetTrackingScaling \
    --target-tracking-scaling-policy-configuration \
    '{"TargetValue":70.0,"PredefinedMetricSpecification":{"PredefinedMetricType":"DynamoDBReadCapacityUtilization"}}' > /dev/null

  python3 - "$dir" "$region" "$steady" "$archive" "$floor_tb" "$stale_tb" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

output, region, steady, archive, floor_tb, stale_tb = sys.argv[1:]
now = datetime.now(timezone.utc)
end = now.replace(hour=0, minute=0, second=0, microsecond=0)
if end == now:
    end -= timedelta(days=1)
steady_start = end - timedelta(days=14)
read_sum, read_max = 360000.0, 6000.0
write_sum, write_max = 72000.0, 1200.0
class_reads, class_writes = 1_000_000.0, 100_000.0
cons_min, prov_max = 12000.0, 1000.0

def point(metric, value, at, **dims):
    return {"MetricName": metric, "Value": value, "Timestamp": at.isoformat(),
            "Dimensions": [{"Name": k, "Value": v} for k, v in dims.items()]}

def hour_of_minutes(metric, per_minute, at, **dims):
    # One statistic set standing for 60 one-minute points of per_minute each:
    # the same hourly Sum (60x) and Maximum as minute data, a 60th of the
    # points (moto rereads every stored point on each GetMetricData).
    return {"MetricName": metric, "Timestamp": at.isoformat(),
            "StatisticValues": {"SampleCount": 60, "Sum": 60 * per_minute, "Minimum": per_minute, "Maximum": per_minute},
            "Dimensions": [{"Name": k, "Value": v} for k, v in dims.items()]}

def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i:i + 250]))

def table_dims(name):
    return {"TableName": name}

# Hourly statistic sets: hourly Sum = 60×value and Maximum = value, as minute data gives (ddb_ondemand_steady_pro.go reads 3600 s periods).
read_per_min, write_per_min = read_max, write_max
steady_pts = []
t = steady_start
while t < end:
    steady_pts.append(hour_of_minutes("ConsumedReadCapacityUnits", read_per_min, t, **table_dims(steady)))
    steady_pts.append(hour_of_minutes("ConsumedWriteCapacityUnits", write_per_min, t, **table_dims(steady)))
    t += timedelta(hours=1)
write_batches("ddb-steady", steady_pts)

# dynamodb-table-class reads the last 24 hours (-usage-days 0 = a 1-day window).
class_pts = []
class_at = now - timedelta(hours=12)
class_pts.append(point("ConsumedReadCapacityUnits", class_reads, class_at, **table_dims(archive)))
class_pts.append(point("ConsumedWriteCapacityUnits", class_writes, class_at, **table_dims(archive)))
write_batches("ddb-class", class_pts)

ping = now - timedelta(hours=6)
activity_pts = []
for name in (steady, archive, floor_tb):
    activity_pts.append(point("ConsumedReadCapacityUnits", 1.0, ping, **table_dims(name)))
    activity_pts.append(point("ConsumedWriteCapacityUnits", 1.0, ping, **table_dims(name)))
write_batches("ddb-act", activity_pts)

floor_start = end - timedelta(days=14)
prov_pts, cons_pts = [], []
for h in range(int((end - floor_start).total_seconds()) // 3600):
    at = floor_start + timedelta(hours=h)
    prov_pts.append(point("ProvisionedReadCapacityUnits", prov_max, at, **table_dims(floor_tb)))
# The floor reader takes the busiest one-minute Sum (60 s period), so one
# minute point an hour at cons_min gives the same peak as minute data.
t = floor_start
while t < end:
    cons_pts.append(point("ConsumedReadCapacityUnits", cons_min, t, **table_dims(floor_tb)))
    t += timedelta(hours=1)
write_batches("ddb-floor-prov", prov_pts)
write_batches("ddb-floor-cons", cons_pts)
PY
  # Moto stores one value per (metric, dimensions, timestamp); Sum and Maximum are read as separate queries.
  for batch in "$dir/ddb-steady-"*.json "$dir/ddb-class-"*.json "$dir/ddb-act-"*.json "$dir/ddb-floor-prov-"*.json "$dir/ddb-floor-cons-"*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/DynamoDB --metric-data "file://$batch"
  done

  scan_pro29e before

  for tbl in "$steady" "$archive" "$floor_tb" "$stale_tb"; do
    p29 dynamodb tag-resource --resource-arn "arn:aws:dynamodb:${region}:123456789012:table/${tbl}" \
      --tags Key=costhound-e2e,Value=partial > /dev/null
  done
  p29 application-autoscaling register-scalable-target --service-namespace dynamodb \
    --resource-id "table/$floor_tb" --scalable-dimension dynamodb:table:ReadCapacityUnits \
    --min-capacity 1000 --max-capacity 4001 > /dev/null
  scan_pro29e partial

  peak_rcu=143
  peak_wcu=29
  p29 dynamodb update-table --table-name "$steady" --billing-mode PROVISIONED \
    --provisioned-throughput "ReadCapacityUnits=${peak_rcu},WriteCapacityUnits=${peak_wcu}" > /dev/null
  p29 dynamodb update-table --table-name "$archive" --table-class STANDARD_INFREQUENT_ACCESS > /dev/null
  p29 application-autoscaling register-scalable-target --service-namespace dynamodb \
    --resource-id "table/$floor_tb" --scalable-dimension dynamodb:table:ReadCapacityUnits \
    --min-capacity 286 --max-capacity 4000 > /dev/null
  p29 dynamodb create-backup --table-name "$stale_tb" --backup-name "${stale_tb}-costhound" > /dev/null 2>&1 || true
  p29 dynamodb delete-table --table-name "$stale_tb" > /dev/null
  scan_pro29e fixed

  python3 - "$dir" "$region" "$steady" "$archive" "$floor_tb" "$stale_tb" "$peak_rcu" "$peak_wcu" <<'PY'
import json
import math
from pathlib import Path
import sys

(output, region, steady, archive, floor_tb, stale_tb, peak_rcu, peak_wcu) = sys.argv[1:]
output = Path(output)
peak_rcu, peak_wcu = int(peak_rcu), int(peak_wcu)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS_MONTH = 730.0
STEADY_HOURS = 336
HOURS_PER_MONTH = HOURS_MONTH

PRICES = {
    "TimedStorage-ByteHrs": 0.25,
    "IA-TimedStorage-ByteHrs": 0.10,
    "ReadRequestUnits": 0.125e-6,
    "WriteRequestUnits": 0.625e-6,
    "IA-ReadRequestUnits": 0.155e-6,
    "IA-WriteRequestUnits": 0.78e-6,
    "ReadCapacityUnit-Hrs": 0.00013,
    "WriteCapacityUnit-Hrs": 0.00065,
}


def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} parked={run.get('parked')} "
        f"skipped={run.get('skipped')}")


def matches(report, check, resource):
    return sorted(
        [f for f in report.get("findings", []) if f["check"] == check and f.get("key", f["resource"]) == resource],
        key=lambda f: f.get("id", f["resource"]),
    )


for run in (before, partial, fixed):
    if run.get("plan") != "team" or run.get("regions") != [region]:
        fail(f"plan/regions: {run.get('plan')} {run.get('regions')}", run)

read_sum, read_max = 360000.0, 6000.0
write_sum, write_max = 72000.0, 1200.0
rru, wru = PRICES["ReadRequestUnits"], PRICES["WriteRequestUnits"]
rcuh, wcuh = PRICES["ReadCapacityUnit-Hrs"], PRICES["WriteCapacityUnit-Hrs"]
od_window = STEADY_HOURS * (read_sum * rru + write_sum * wru)
prov_window = 0.0
for _ in range(14):
    rcu = max(1, math.ceil(read_max / 60 / 0.70))
    wcu = max(1, math.ceil(write_max / 60 / 0.70))
    prov_window += rcu * 24 * rcuh + wcu * 24 * wcuh
steady_amt = round((od_window * HOURS_MONTH / STEADY_HOURS) - (prov_window * HOURS_MONTH / STEADY_HOURS), 2)

gb = 500.0
# The class traffic plus the activity ping (1 read, 1 write) both fall in the 24-hour window.
class_reads, class_writes = 1_000_000.0 + 1.0, 100_000.0 + 1.0
# The free 25 GB covers the region's Standard storage first: the stale table's
# 10 GB is Standard too, so the archive adds over(510) - over(10) = 485 GB.
region_std_gb = gb + 10.0
w = 1
m = HOURS_MONTH / (w * 24)
ps, ia = PRICES["TimedStorage-ByteHrs"], PRICES["IA-TimedStorage-ByteHrs"]
ddb_free = 25.0
over = lambda v: max(0.0, v - ddb_free)
now_store = (over(region_std_gb) - over(region_std_gb - gb)) * ps
now_io = class_reads * m * PRICES["ReadRequestUnits"] + class_writes * m * PRICES["WriteRequestUnits"]
then_store, then_io = gb * ia, class_reads * m * PRICES["IA-ReadRequestUnits"] + class_writes * m * PRICES["IA-WriteRequestUnits"]
archive_amt = now_store + now_io - then_store - then_io

floor_amt = (1000 - 286) * PRICES["ReadCapacityUnit-Hrs"] * HOURS_MONTH

stale_gb = 10.0
stale_amt = stale_gb * PRICES["TimedStorage-ByteHrs"]

expected = {
    "dynamodb-ondemand-steady": (steady, steady_amt, {"peak_rcu": str(peak_rcu), "peak_wcu": str(peak_wcu)}),
    "dynamodb-table-class": (archive, archive_amt, {"to_class": "STANDARD_INFREQUENT_ACCESS", "class": "STANDARD"}),
    "dynamodb-autoscaling-floor": (floor_tb, floor_amt, {}),
    "dynamodb-stale-ondemand": (stale_tb, stale_amt, {"class": "STANDARD"}),
}

original = {}
for check, (name, amount, facts) in expected.items():
    got = matches(before, check, name)
    if len(got) != 1:
        fail(f"before {check}: want one finding for {name}", before)
    f = original[check] = got[0]
    if not f.get("priced") or not math.isclose(f.get("monthly_usd", 0), amount, abs_tol=0.05):
        fail(f"before {check}: amount want {amount:.4f} got {f.get('monthly_usd')}", before)
    for k, v in facts.items():
        if f.get("facts", {}).get(k) != v:
            fail(f"before {check}: fact {k} want {v!r} got {f.get('facts', {}).get(k)!r}", before)

for check, (name, _amount, _facts) in expected.items():
    if not matches(partial, check, name):
        fail(f"partial {check}: finding must remain", partial)
if partial.get("ledger", {}).get("this_run_fixes", 0) != 0:
    fail("partial: must not book", partial)

for check, (name, _amount, _facts) in expected.items():
    if matches(fixed, check, name):
        fail(f"fixed {check}: finding must be gone", fixed)
resolved = sorted(fixed.get("diff", {}).get("resolved") or [], key=lambda d: d.get("id", ""))
for check, (_name, _amt, _facts) in expected.items():
    if not any(d.get("id") == original[check].get("id") for d in resolved):
        fail(f"fixed {check}: missing from diff.resolved", fixed)

entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") in expected}
if set(booked) != set(expected):
    fail(f"ledger: want {set(expected)} got {set(booked)}", fixed)
for check, e in booked.items():
    f = original[check]
    if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (f.get("id"), f.get("resource"), f.get("monthly_usd")):
        fail(f"ledger mismatch {check}: {e} vs {f}", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != len(expected):
    fail(f"fixed: ledger must book {len(expected)} fixes", fixed)

print(
    "E2E PASS (pro 11-29e): dynamodb-ondemand-steady, dynamodb-table-class, "
    "dynamodb-autoscaling-floor, dynamodb-stale-ondemand"
)
PY
)