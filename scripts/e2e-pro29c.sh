# Sourced by e2e-moto.sh after e2e-pro29b.sh. Pro check: s3-cold-standard-bucket.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29c.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29c() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  bucket=e2e-pro29c-cold
  filter_id=EntireBucket
  p29 s3api create-bucket --bucket "$bucket" > /dev/null
  p29 s3api put-bucket-tagging --bucket "$bucket" --tagging 'TagSet=[{Key=e2e-fixture,Value=pro29c}]' > /dev/null

  python3 - "$dir" "$region" "$bucket" "$filter_id" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

output, region, bucket, filter_id = sys.argv[1:]
now = datetime.now(timezone.utc)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
end = midnight
if end == now:
    end -= timedelta(days=1)
start = end - timedelta(days=30)

def point(metric, value, at, **dims):
    return {"MetricName": metric, "Value": value, "Timestamp": at.isoformat(),
            "Dimensions": [{"Name": name, "Value": value} for name, value in dims.items()]}

def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i:i + 250]))

# 3 TiB Standard; object count for eligible-bytes math and the $20 floor.
std_bytes = 3 * (1 << 40)
objects = 500_000
recent = [now - timedelta(hours=6), now - timedelta(hours=30)]
usage_pts = []
for at in recent:
    usage_pts.append(point("BucketSizeBytes", std_bytes, at, BucketName=bucket, StorageType="StandardStorage"))
    usage_pts.append(point("NumberOfObjects", objects, at, BucketName=bucket, StorageType="AllStorageTypes"))
write_batches("s3size", usage_pts)

req_pts = []
for day in (start, start + timedelta(days=1)):
    req_pts.append(point("AllRequests", 1200.0, day + timedelta(hours=12),
                         BucketName=bucket, FilterId=filter_id))
# No GetRequests points: the reader treats a missing series as 0 GETs.
write_batches("s3req", req_pts)
PY

  for batch in "$dir/s3size-"*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/S3 --metric-data "file://$batch"
  done
  for batch in "$dir/s3req-"*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/S3 --metric-data "file://$batch"
  done

  scan_pro29c before

  # Partial: prefix lifecycle into IT is OtherLifecycle, not a whole-bucket fix
  # (report.s3ColdStandardFixed); keepS3ColdStandard parks the prior estimate.
  p29 s3api put-bucket-lifecycle-configuration --bucket "$bucket" --lifecycle-configuration \
    '{"Rules":[{"ID":"e2e-pro29c-partial","Status":"Enabled","Filter":{"Prefix":"logs/"},"Transitions":[{"Days":0,"StorageClass":"INTELLIGENT_TIERING"}]}]}' \
    > /dev/null
  scan_pro29c partial

  p29 s3api put-bucket-lifecycle-configuration --bucket "$bucket" --lifecycle-configuration \
    '{"Rules":[{"ID":"costhound-intelligent-tiering","Status":"Enabled","Filter":{},"Transitions":[{"Days":0,"StorageClass":"INTELLIGENT_TIERING"}],"NoncurrentVersionTransitions":[{"NoncurrentDays":0,"StorageClass":"INTELLIGENT_TIERING"}]}]}' \
    > /dev/null
  scan_pro29c fixed

  python3 - "$dir" "$region" "$bucket" "$filter_id" <<'PY'
import json
import math
from datetime import datetime, timedelta, timezone
from pathlib import Path
import sys

(output, region, bucket, filter_id) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())
check = "s3-cold-standard-bucket"
arn = f"arn:aws:s3:::{bucket}"

def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} pending_s3_cold_standard={run.get('pending_s3_cold_standard')} skipped={run.get('skipped')}")

def matches(report, key):
    return sorted(
        [f for f in report.get("findings", []) if f["check"] == check and f.get("key", f["resource"]) == key],
        key=lambda f: f.get("id", f["resource"]),
    )

for run in (before, partial, fixed):
    if run["plan"] != "team" or run["regions"] != [region]:
        fail(f"plan/regions: {run['plan']} {run['regions']}", run)

now = datetime.now(timezone.utc)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
end = midnight
if end == now:
    end -= timedelta(days=1)
window_start = (end - timedelta(days=30)).strftime("%Y-%m-%d")

# us-east-1 built-ins: s3StandardUSEast1 tiers and s3ColdUSEast1 (inventory/s3_tiering_pro.go,
# inventory/s3_cold_standard_pro.go). eligible = std - objects*128KiB;
# StandardUSD = s3StandardMonthly(std)-s3StandardMonthly(std-eligible);
# MonthlyUSD = StandardUSD - eligible_gib*0.0125 - objects*0.0000025.
std_bytes = 3 * (1 << 40)
objects = 500_000
small = 128 << 10
eligible = max(0.0, std_bytes - objects * small)
tiers = [(0, 51200, 0.023), (51200, 512000, 0.022), (512000, float("inf"), 0.021)]
ia, monitor = 0.0125, 0.0000025

def s3_standard_monthly(b):
    gb = b / (1 << 30)
    monthly = 0.0
    for begin, end, usd in tiers:
        monthly += max(0.0, min(gb, end) - begin) * usd
    return monthly

standard_usd = s3_standard_monthly(std_bytes) - s3_standard_monthly(std_bytes - eligible)
expected_amt = standard_usd - eligible / (1 << 30) * ia - objects * monitor
eligible_gib = eligible / (1 << 30)

before_hits = matches(before, arn)
if len(before_hits) != 1:
    fail("before: want one finding", before)
orig = before_hits[0]
if not orig["priced"] or not math.isclose(orig["monthly_usd"], expected_amt, abs_tol=0.02):
    fail(f"before: amount want {expected_amt:.4f} got {orig.get('monthly_usd')}", before)
want_facts = {
    "bucket": bucket,
    "region": region,
    "metrics_filter_id": filter_id,
    "window_start": window_start,
    "objects": f"{objects:.0f}",
    "standard_bytes": f"{std_bytes:.0f}",
    "eligible_gib": f"{eligible_gib:.1f}",
}
for k, v in want_facts.items():
    if orig["facts"].get(k) != v:
        fail(f"before: fact {k} want {v!r} got {orig['facts'].get(k)!r}", before)

if matches(partial, arn):
    fail("partial: finding must disappear (HasTransitionOrExpiry)", partial)
pending = partial.get("pending_s3_cold_standard") or []
if len(pending) != 1 or pending[0].get("key") != arn:
    fail("partial: want one pending_s3_cold_standard", partial)
if partial.get("ledger", {}).get("this_run_fixes", 0) != 0:
    fail("partial: must not book", partial)

if matches(fixed, arn):
    fail("fixed: finding gone", fixed)
if fixed.get("pending_s3_cold_standard"):
    fail("fixed: pending must clear", fixed)
resolved = sorted(fixed.get("diff", {}).get("resolved") or [], key=lambda d: d.get("id", ""))
if not any(d.get("id") == orig["id"] for d in resolved):
    fail("fixed: resolved must list the finding", fixed)

entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = [e for e in entries if e.get("check") == check and e.get("resource") == bucket]
if len(booked) != 1:
    fail(f"ledger: want one booking got {booked}", fixed)
e = booked[0]
if (e["id"], e["resource"], e["monthly_usd"]) != (orig["id"], orig["resource"], orig["monthly_usd"]):
    fail(f"ledger entry mismatch {e} vs {orig}", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != 1:
    fail("fixed: ledger must book once", fixed)

print("E2E PASS (pro 11-29c): s3-cold-standard-bucket")
PY
)