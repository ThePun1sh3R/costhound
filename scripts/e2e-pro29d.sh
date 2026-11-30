# Sourced by e2e-moto.sh after e2e-pro29c.sh. Pro checks: rds-oversized,
# aurora-storage-config, rds-piops-to-gp3, rds-multiaz-nonprod.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29d.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29d() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  # Resize needs an available standalone MySQL/MariaDB/PostgreSQL DB in a
  # current non-burstable family, outside idle-rds and off-hours. There is no
  # separate age or tag gate. Its priced class ladder needs a smaller shape,
  # EC2 EBS bandwidth for that shape, and a successful, uncovered RI read.
  resize=e2e-pro29d-resize
  p29 rds create-db-instance --db-instance-identifier "$resize" --db-instance-class db.r6g.xlarge \
    --engine postgres --engine-version 16.4 --allocated-storage 100 --storage-type gp3 \
    --master-username e2e --master-user-password e2e-password-1 --tags Key=e2e-fixture,Value=e2e-pro29d > /dev/null
  resize_key=$(p29 rds describe-db-instances --db-instance-identifier "$resize" --query 'DBInstances[0].DbiResourceId')

  # Aurora needs an available provisioned cluster with an ARN, known storage
  # type, creation before the window, and at least one known provisioned
  # member. It can't be global or idle, and the two configurations must
  # differ by at least $20/month. Moto's default storage type is gp2.
  aurora=e2e-pro29d-aurora
  aurora_writer=e2e-pro29d-aurora-writer
  aurora_reader=e2e-pro29d-aurora-reader
  p29 rds create-db-cluster --db-cluster-identifier "$aurora" --engine aurora-postgresql \
    --engine-version 16.4 --engine-mode provisioned --master-username e2e \
    --master-user-password e2e-password-1 --tags Key=e2e-fixture,Value=e2e-pro29d > /dev/null
  p29 rds modify-db-cluster --db-cluster-identifier "$aurora" --storage-type aurora --apply-immediately > /dev/null
  for member in "$aurora_writer" "$aurora_reader"; do
    p29 rds create-db-instance --db-instance-identifier "$member" --db-cluster-identifier "$aurora" \
      --engine aurora-postgresql --db-instance-class db.r6g.xlarge --tags Key=e2e-fixture,Value=e2e-pro29d > /dev/null
  done

  # gp3 needs an available standalone io1 DB on a supported engine, with
  # positive storage and provisioned IOPS. Below 400 GiB, PostgreSQL peaks
  # with 20% headroom must fit 3,000 IOPS / 125 MiB/s. All five Single-AZ
  # rates must be present for pricing, including the two unused gp3 extras.
  piops=e2e-pro29d-piops
  piops_arn=$(p29 rds create-db-instance --db-instance-identifier "$piops" --db-instance-class db.t4g.medium \
    --engine postgres --engine-version 16.4 --allocated-storage 100 --storage-type io1 --iops 3000 \
    --master-username e2e --master-user-password e2e-password-1 --tags Key=e2e-fixture,Value=e2e-pro29d \
    --query DBInstance.DBInstanceArn)

  # Multi-AZ needs an available standalone Multi-AZ DB (no Aurora or SQL
  # Server) and a recognized nonproduction tag. Environment=dev matches the
  # case-insensitive key/value allowlists. No age or metrics gate applies.
  multiaz=e2e-pro29d-multiaz
  multiaz_arn=$(p29 rds create-db-instance --db-instance-identifier "$multiaz" --db-instance-class db.t4g.medium \
    --engine postgres --engine-version 16.4 --allocated-storage 100 --storage-type gp3 --multi-az \
    --master-username e2e --master-user-password e2e-password-1 \
    --tags Key=e2e-fixture,Value=e2e-pro29d Key=Environment,Value=dev --query DBInstance.DBInstanceArn)

  python3 - "$dir" "$resize" "$aurora" "$aurora_writer" "$aurora_reader" "$piops" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

output, resize, aurora, writer, reader, piops = sys.argv[1:]
now = datetime.now(timezone.utc)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
mib, gib = 1 << 20, 1 << 30

def point(metric, value, at, **dims):
    return {"MetricName": metric, "Value": value, "Timestamp": at.isoformat(),
            "Dimensions": [{"Name": name, "Value": value} for name, value in dims.items()]}

def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i:i + 250]))

# -usage-days 0 takes one full UTC day for these three readers. Seed both
# possible days if midnight rolls over during the scans. Resize and io1
# each need a complete hourly series with at least one bucket per metric
# per day. CPU projects to 20%, memory to 4 of 16 GiB, and 2 MiB/s fits
# even the 10% limit for an "Up to" bandwidth row.
points = []
for day in (midnight - timedelta(days=1), midnight):
    at = day + timedelta(minutes=5) if day < midnight else day
    for metric, value in (("CPUUtilization", 10), ("FreeableMemory", 28 * gib),
                          ("ReadThroughput", mib), ("WriteThroughput", mib)):
        points.append(point(metric, value, at, DBInstanceIdentifier=resize))
    for metric, value in (("ReadIOPS", 500), ("WriteIOPS", 300),
                          ("ReadThroughput", 10 * mib), ("WriteThroughput", 5 * mib)):
        points.append(point(metric, value, at, DBInstanceIdentifier=piops))
    # Aurora needs daily Sum for each I/O series and Maximum for used bytes.
    for metric, value in (("VolumeReadIOPs", 50_000_000), ("VolumeWriteIOPs", 20_000_000),
                          ("VolumeBytesUsed", 100 * gib)):
        points.append(point(metric, value, at, DBClusterIdentifier=aurora))
    # The idle-cluster reader also includes the current UTC day. Give both
    # members positive connections so the cluster is known to be active.
    for member in (writer, reader):
        points.append(point("CPUUtilization", 10, at, DBInstanceIdentifier=member))
        points.append(point("DatabaseConnections", 3, at, DBInstanceIdentifier=member))
points.append(point("DatabaseConnections", 3, now - timedelta(minutes=5), DBInstanceIdentifier=resize))
write_batches("rds", points)
PY
  for batch in "$dir/rds-"*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/RDS --metric-data "file://$batch"
  done

  scan_pro29d before

  # Stopping compute leaves the resize target and Aurora storage unchanged.
  # Both estimates must stay pending. The other two get a cosmetic tag.
  p29 rds stop-db-instance --db-instance-identifier "$resize" > /dev/null
  p29 rds stop-db-cluster --db-cluster-identifier "$aurora" > /dev/null
  for arn in "$piops_arn" "$multiaz_arn"; do
    p29 rds add-tags-to-resource --resource-name "$arn" --tags Key=e2e-pro29d-stage,Value=partial > /dev/null
  done
  scan_pro29d partial

  p29 rds start-db-instance --db-instance-identifier "$resize" > /dev/null
  p29 rds start-db-cluster --db-cluster-identifier "$aurora" > /dev/null
  p29 rds modify-db-instance --db-instance-identifier "$resize" --db-instance-class db.r6g.large > /dev/null
  p29 rds modify-db-cluster --db-cluster-identifier "$aurora" --storage-type aurora-iopt1 --apply-immediately > /dev/null
  p29 rds modify-db-instance --db-instance-identifier "$piops" --storage-type gp3 --apply-immediately > /dev/null
  p29 rds modify-db-instance --db-instance-identifier "$multiaz" --no-multi-az --apply-immediately > /dev/null
  p29 rds describe-db-instances --db-instance-identifier "$piops" --query 'DBInstances[0].StorageType' > "$dir/piops-storage"
  p29 rds describe-db-instances --db-instance-identifier "$multiaz" --query 'DBInstances[0].MultiAZ' > "$dir/multiaz-enabled"
  scan_pro29d fixed

  python3 - "$dir" "$region" "$resize" "$resize_key" "$aurora" "$piops" "$multiaz" "$multiaz_arn" <<'PY'
import json
import math
from pathlib import Path
import sys

output, region, resize, resize_key, aurora, piops, multiaz, multiaz_arn = sys.argv[1:]
output = Path(output)

def require(condition, message, run):
    if not condition:
        pending = {key: value for key, value in run.items() if key.startswith("pending_")}
        raise AssertionError(
            f"{message} findings={run.get('findings')} pending={pending} skipped={run.get('skipped')}")

def matches(rows, check, key):
    return [f for f in rows or [] if f["check"] == check and f.get("key", f["resource"]) == key]

def original_amount(row, finding):
    return (row.get("id"), row.get("resource"), row.get("monthly_usd")) == (
        finding.get("id"), finding.get("resource"), finding.get("monthly_usd"))

before, partial, fixed = (json.loads((output / f"{stage}.json").read_text()) for stage in ("before", "partial", "fixed"))
for stage, run in (("before", before), ("partial", partial), ("fixed", fixed)):
    require(run.get("plan") == "team" and run.get("regions") == [region],
            f"{stage}: unexpected plan/regions {run.get('plan')} {run.get('regions')}", run)

hours = 730
aurora_io = (50_000_000 + 20_000_000) * 30.4 * 0.0000002
aurora_uplift = 2 * hours * (0.675 - 0.519) + 100 * (0.225 - 0.100)
expected = {
    "rds-oversized": (resize, resize_key, (0.450 - 0.225) * hours,
                      {"class": "db.r6g.xlarge", "to_class": "db.r6g.large", "window_days": "1"},
                      "pending_rds_resizes"),
    "aurora-storage-config": (aurora, aurora, aurora_io - aurora_uplift,
                              {"storage_type": "aurora", "target_storage_type": "aurora-iopt1",
                               "monthly_io_usd": f"{aurora_io:.2f}", "monthly_uplift_usd": f"{aurora_uplift:.2f}"},
                              "pending_aurora_storage_changes"),
    "rds-piops-to-gp3": (piops, piops, 100 * (0.125 - 0.115) + 3000 * 0.10,
                        {"storage_type": "io1", "gib": "100", "iops": "3000",
                         "target_iops": "3000", "target_throughput": "125"}, None),
    "rds-multiaz-nonprod": (multiaz, multiaz_arn, (0.129 - 0.065) * hours + 100 * (0.230 - 0.115),
                           {"storage": "gp3", "gib": "100", "labels": "Environment=dev"}, None),
}

require(fixed.get("rds_instance_classes", {}).get(region, {}).get(resize_key) == "db.r6g.large",
        "fixed: resize target class must be observed", fixed)
require(fixed.get("aurora_storage_types", {}).get(region, {}).get(aurora) == "aurora-iopt1",
        "fixed: Aurora target storage type must be observed", fixed)
require((output / "piops-storage").read_text().strip() == "gp3",
        "fixed: io1 fixture must have gp3 storage", fixed)
require((output / "multiaz-enabled").read_text().strip().lower() == "false",
        "fixed: Multi-AZ fixture must be Single-AZ", fixed)

ledger = output / "history" / before["account"] / "ledger.json"
entries = json.loads(ledger.read_text()) or [] if ledger.is_file() else []
partial_resolved = (partial.get("diff") or {}).get("resolved") or []
fixed_resolved = (fixed.get("diff") or {}).get("resolved") or []

for check, (resource, key, amount, facts, pending_key) in expected.items():
    hits = matches(before.get("findings"), check, key)
    require(len(hits) == 1, f"before: {check} {key} expected one finding, got {hits}", before)
    orig = hits[0]
    require(orig.get("id") and orig.get("resource") == resource and orig.get("priced") is True
            and math.isclose(orig.get("monthly_usd", 0), amount, rel_tol=0, abs_tol=0.005),
            f"before: {check} expected a priced finding for {resource} at ${amount:.2f}, got {orig}", before)
    for name, value in facts.items():
        require(orig.get("facts", {}).get(name) == value, f"before: {check} expected {name}={value}", before)

    partial_hits = matches(partial.get("findings"), check, key)
    if pending_key:
        require(not partial_hits, f"partial: {check} should leave findings while stopped", partial)
        partial_hits = matches(partial.get(pending_key), check, key)
        require(not matches(fixed.get(pending_key), check, key), f"fixed: {check} still pending", fixed)
    require(len(partial_hits) == 1 and original_amount(partial_hits[0], orig),
            f"partial: {check} expected the original estimate in {pending_key or 'findings'}", partial)
    require(not matches(partial_resolved, check, key), f"partial: {check} must not resolve", partial)
    require(not matches(fixed.get("findings"), check, key), f"fixed: {check} still reported", fixed)

    # BUG?: diff_pro.go's generic disappearance rule can book gp3 when the
    # DB is stopped, or Multi-AZ when its nonprod tag is removed. Here the
    # observed storage/deployment changes above establish the intended fixes.
    resolved = matches(fixed_resolved, check, key)
    require(len(resolved) == 1 and original_amount(resolved[0], orig),
            f"fixed: {check} expected one resolved original finding, got {resolved}", fixed)
    booked = [e for e in entries if e.get("check") == check and e.get("resource") == resource]
    require(len(booked) == 1 and original_amount(booked[0], orig) and "back_at" not in booked[0],
            f"ledger: {check} expected one original booking, got {booked}", fixed)

print("E2E PASS (pro 11-29d): rds-oversized, aurora-storage-config, rds-piops-to-gp3, rds-multiaz-nonprod")
PY
)
