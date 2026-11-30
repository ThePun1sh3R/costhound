# Sourced by e2e-moto.sh after e2e-pro29f.sh (or after e2e-pro29e.sh until that lane lands).
# Pro/free checks: idle-efs, efs-provisioned-throughput, efs-no-mount-targets.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29g.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29g() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  idle_nm=e2e-pro29g-idle
  nomount_nm=e2e-pro29g-nomount
  prov_nm=e2e-pro29g-prov
  idle_fs=$(p29 efs create-file-system --performance-mode generalPurpose --throughput-mode bursting \
    --tags Key=Name,Value="$idle_nm" Key=e2e-fixture,Value=pro29g --query FileSystemId)
  efs_vpc=$(p29 ec2 create-vpc --cidr-block 10.47.0.0/16 --query Vpc.VpcId)
  efs_sub=$(p29 ec2 create-subnet --vpc-id "$efs_vpc" --cidr-block 10.47.1.0/24 --availability-zone "${region}a" --query Subnet.SubnetId)
  p29 efs create-mount-target --file-system-id "$idle_fs" --subnet-id "$efs_sub" > /dev/null

  nomount_fs=$(p29 efs create-file-system --performance-mode generalPurpose --throughput-mode bursting \
    --tags Key=Name,Value="$nomount_nm" Key=e2e-fixture,Value=pro29g --query FileSystemId)

  prov_fs=$(p29 efs create-file-system --performance-mode generalPurpose --throughput-mode provisioned \
    --provisioned-throughput-in-mibps 150 \
    --tags Key=Name,Value="$prov_nm" Key=e2e-fixture,Value=pro29g --query FileSystemId)

  python3 - "$dir" "$region" "$idle_fs" "$nomount_fs" "$prov_fs" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

output, region, idle_fs, nomount_fs, prov_fs = sys.argv[1:]
now = datetime.now(timezone.utc)
end = now.replace(hour=0, minute=0, second=0, microsecond=0)
if end == now:
    end -= timedelta(days=1)
start = end - timedelta(days=1)
peak_mibps = 60.0
peak_sum = peak_mibps * 3600 * (1024 * 1024)
read_b, write_b, meta_b = 70e9, 14e9, 1.4e9
gib = 1 << 30

def point(metric, value, at, fs_id):
    return {"MetricName": metric, "Value": value, "Timestamp": at.isoformat(),
            "Dimensions": [{"Name": "FileSystemId", "Value": fs_id}]}

def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i:i + 250]))

idle_pts = []
for hrs in (6, 18):
    idle_pts.append(point("ClientConnections", 0.0, now - timedelta(hours=hrs), idle_fs))
write_batches("efs-idle-conn", idle_pts)

prov_pts = []
at = start
prov_pts.append(point("DataReadIOBytes", read_b, at, prov_fs))
prov_pts.append(point("DataWriteIOBytes", write_b, at, prov_fs))
prov_pts.append(point("MetadataIOBytes", meta_b, at, prov_fs))
for h in range(24):
    ts = start + timedelta(hours=h)
    val = peak_sum if h == 5 else 0.0
    prov_pts.append(point("TotalIOBytes", val, ts, prov_fs))
write_batches("efs-prov", prov_pts)
PY
  for batch in "$dir"/efs-idle-conn-*.json "$dir"/efs-prov-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/EFS --metric-data "file://$batch"
  done

  scan_pro29g before

  for fs in "$idle_fs" "$nomount_fs" "$prov_fs"; do
    p29 efs tag-resource --resource-id "$fs" \
      --tags Key=costhound-e2e,Value=partial > /dev/null
  done
  scan_pro29g partial

  mt_id=$(p29 efs describe-mount-targets --file-system-id "$idle_fs" --query 'MountTargets[0].MountTargetId')
  p29 efs delete-mount-target --mount-target-id "$mt_id" > /dev/null
  p29 efs delete-file-system --file-system-id "$idle_fs" > /dev/null
  p29 efs delete-file-system --file-system-id "$nomount_fs" > /dev/null
  p29 efs update-file-system --file-system-id "$prov_fs" --throughput-mode elastic > /dev/null
  scan_pro29g fixed

  python3 - "$dir" "$region" "$idle_fs" "$nomount_fs" "$prov_fs" <<'PY'
import json
import math
from pathlib import Path
import sys

(output, region, idle_fs, nomount_fs, prov_fs) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

MONTH_DAYS = 30.4167
STD_GB = 0.30
TP_RATE = 6.0
EL_READ = 0.03
EL_WRITE = 0.06
gib = 1 << 30
store_gib = 100.0
prov_gib = 1024.0
prov_mibps = 150.0
baseline_mibps = prov_gib * 50 / 1024
bill_mibps = max(0, prov_mibps - baseline_mibps)
read_gb, write_gb, meta_gb = 70.0, 14.0, 1.4
window = 1


def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} parked={run.get('parked')} "
        f"skipped={run.get('skipped')}")


def matches(report, check, key):
    return sorted(
        [f for f in report.get("findings", []) if f["check"] == check and f.get("key", f["resource"]) == key],
        key=lambda f: f.get("id", f["resource"]),
    )


for run in (before, partial, fixed):
    if run.get("plan") != "team" or run.get("regions") != [region]:
        fail(f"plan/regions: {run.get('plan')} {run.get('regions')}", run)

idle_amt = round(store_gib * STD_GB, 2)
nomount_amt = idle_amt
today_tp = bill_mibps * TP_RATE
elastic = (read_gb * EL_READ + (write_gb + meta_gb) * EL_WRITE) / window * MONTH_DAYS
prov_amt = round(today_tp - elastic, 2)

expected = {
    "idle-efs": (idle_fs, idle_amt, {"mount_targets": "1", "window_days": "1", "file_system": idle_fs}),
  # efs-no-mount-targets books when the file system is gone (default diff), not via fix bundles.
    "efs-no-mount-targets": (nomount_fs, nomount_amt, {"mount_targets": "0", "file_system": nomount_fs}),
  # fixplan/kinds.go:699 is review-only for bundles; ledger still books priced resolved (ledger_pro.go:142).
    "efs-provisioned-throughput": (
        prov_fs, prov_amt,
        {"route": "elastic", "mode": "provisioned", "filesystem": prov_fs,
         "provisioned_mibps": "150", "baseline_mibps": str(int(baseline_mibps))},
    ),
}

original = {}
for check, (key, amount, facts) in expected.items():
    got = matches(before, check, key)
    if len(got) != 1:
        fail(f"before {check}: want one finding for {key}", before)
    f = original[check] = got[0]
    if not f.get("priced") or not math.isclose(f.get("monthly_usd", 0), amount, abs_tol=0.05):
        fail(f"before {check}: amount want {amount:.4f} got {f.get('monthly_usd')}", before)
    for k, v in facts.items():
        if f.get("facts", {}).get(k) != v:
            fail(f"before {check}: fact {k} want {v!r} got {f.get('facts', {}).get(k)!r}", before)

for check, (key, _a, _f) in expected.items():
    if not matches(partial, check, key):
        fail(f"partial {check}: finding must remain", partial)
if partial.get("ledger", {}).get("this_run_fixes", 0) != 0:
    fail("partial: must not book", partial)

for check, (key, _a, _f) in expected.items():
    if matches(fixed, check, key):
        fail(f"fixed {check}: finding must be gone", fixed)
resolved = sorted(fixed.get("diff", {}).get("resolved") or [], key=lambda d: d.get("id", ""))
for check, (_key, _amt, _facts) in expected.items():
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
    "E2E PASS (pro 11-29g): idle-efs, efs-provisioned-throughput, efs-no-mount-targets"
)
PY
)