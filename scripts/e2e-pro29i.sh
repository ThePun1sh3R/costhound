# Sourced by e2e-moto.sh after e2e-pro29h.sh. Pro checks: idle-rds,
# idle-rds-replica, rds-extended-support, idle-db-cluster.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29i.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29i() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29i'
  idle=e2e-pro29i-idle
  ext=e2e-pro29i-ext
  rep_src=e2e-pro29i-replica-src
  rep=e2e-pro29i-replica
  cluster=e2e-pro29i-cluster
  cluster_w=e2e-pro29i-cluster-w

  p29 rds create-db-instance --db-instance-identifier "$idle" --db-instance-class db.t4g.small \
    --engine postgres --engine-version 16.4 --allocated-storage 20 --storage-type gp3 \
    --master-username e2e --master-user-password e2e-password-1 --tags "$tag" > /dev/null

  p29 rds create-db-instance --db-instance-identifier "$ext" --db-instance-class db.t4g.small \
    --engine postgres --engine-version 12.19 --allocated-storage 20 --storage-type gp3 \
    --master-username e2e --master-user-password e2e-password-1 --tags "$tag" > /dev/null

  p29 rds create-db-instance --db-instance-identifier "$rep_src" --db-instance-class db.t4g.small \
    --engine mysql --engine-version 8.4.7 --allocated-storage 20 --storage-type gp3 \
    --master-username e2e --master-user-password e2e-password-1 --tags "$tag" > /dev/null

  p29 rds create-db-instance-read-replica --db-instance-identifier "$rep" \
    --source-db-instance-identifier "$rep_src" --db-instance-class db.t4g.small \
    --tags "$tag" > /dev/null

  p29 rds create-db-cluster --db-cluster-identifier "$cluster" --engine aurora-postgresql \
    --engine-version 16.4 --engine-mode provisioned --master-username e2e \
    --master-user-password e2e-password-1 --tags "$tag" > /dev/null
  p29 rds create-db-instance --db-instance-identifier "$cluster_w" --db-cluster-identifier "$cluster" \
    --engine aurora-postgresql --db-instance-class db.t4g.medium --tags "$tag" > /dev/null

  python3 - "$dir" "$idle" "$ext" "$rep_src" "$rep" "$cluster_w" <<'PY'
# Metric windows (see internal/inventory/tail.go, usage.go statMetrics, dbcluster_pro.go):
# idle-rds / idle-rds-replica tail: [now-max(days,1)*24h, now), Period 86400, default Sum.
# idle-db-cluster: [UTC midnight-days, now) (dbcluster_pro.go readMetricWindow), CPU Average; DatabaseConnections Maximum;
# IamDbAuthConnectionRequests Sum (aurora-postgresql).
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

output, idle, ext, rep_src, rep, cluster_w = sys.argv[1:]
now = datetime.now(timezone.utc)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
idle_in = now - timedelta(hours=14)

def point(metric, value, at, db_id):
    return {
        "MetricName": metric,
        "Value": value,
        "Timestamp": at.isoformat(),
        "Dimensions": [{"Name": "DBInstanceIdentifier", "Value": db_id}],
    }

def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i : i + 250]))

def tail_idle(db_id):
    pts = [point("CPUUtilization", 4.0, idle_in, db_id)]
    for m in ("DatabaseConnections", "ConnectionAttempts", "IamDbAuthConnectionRequests"):
        pts.append(point(m, 0.0, idle_in, db_id))
    return pts

points = []
points.extend(tail_idle(idle))
# Keep the extended-support DB busy so idle-rds does not also report it.
points.append(point("CPUUtilization", 4.0, idle_in, ext))
points.append(point("DatabaseConnections", 2.0, idle_in, ext))
points.extend(tail_idle(rep))
points.append(point("CPUUtilization", 5.0, idle_in, rep_src))
points.append(point("DatabaseConnections", 4.0, idle_in, rep_src))

# Today's point sits at 00:00 UTC (as in 29d): at noon it lay in the future
# for a scan before 12:00 UTC, so today's slot had no data and the cluster
# went unjudged.
for day in (midnight - timedelta(days=1), midnight):
    at = day + timedelta(hours=12) if day < midnight else day
    for m, v in (("CPUUtilization", 5.0), ("DatabaseConnections", 0.0), ("IamDbAuthConnectionRequests", 0.0)):
        points.append(point(m, v, at, cluster_w))

write_batches("rds29i", points)
PY

  for batch in "$dir"/rds29i-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/RDS --metric-data "file://$batch"
  done

  scan_pro29i before

  idle_arn=$(p29 rds describe-db-instances --db-instance-identifier "$idle" --query 'DBInstances[0].DBInstanceArn')
  ext_arn=$(p29 rds describe-db-instances --db-instance-identifier "$ext" --query 'DBInstances[0].DBInstanceArn')
  rep_arn=$(p29 rds describe-db-instances --db-instance-identifier "$rep" --query 'DBInstances[0].DBInstanceArn')
  cluster_arn=$(p29 rds describe-db-clusters --db-cluster-identifier "$cluster" --query 'DBClusters[0].DBClusterArn')
  for arn in "$idle_arn" "$ext_arn" "$rep_arn" "$cluster_arn"; do
    p29 rds add-tags-to-resource --resource-name "$arn" --tags Key=e2e-pro29i-stage,Value=partial > /dev/null
  done
  scan_pro29i partial

  snap="${idle}-final"
  p29 rds delete-db-instance --db-instance-identifier "$idle" --final-db-snapshot-identifier "$snap" > /dev/null
  p29 rds delete-db-instance --db-instance-identifier "$rep" --skip-final-snapshot > /dev/null
  p29 rds modify-db-instance --db-instance-identifier "$ext" --engine-version 16.4 \
    --allow-major-version-upgrade --apply-immediately > /dev/null
  # idle-db-cluster's Fix lines: delete each member instance, then the cluster (internal/checks/idle_db_cluster.go dbClusterFix).
  p29 rds delete-db-instance --db-instance-identifier "$cluster_w" > /dev/null
  p29 rds delete-db-cluster --db-cluster-identifier "$cluster" --final-db-snapshot-identifier "${cluster}-final" > /dev/null

  scan_pro29i fixed

  python3 - "$dir" "$region" "$idle" "$ext" "$rep_src" "$rep" "$cluster" "$cluster_w" <<'PY'
import json
import math
from pathlib import Path
import sys

(output, region, idle, ext, rep_src, rep, cluster, cluster_w) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# Live AmazonRDS us-east-1 rows, checked 2026-11-29, served by the moto fake when pro29i exists.
PG_T4G_SMALL = 0.032
MYSQL_T4G_SMALL = 0.032
AURORA_PG_T4G_MEDIUM = 0.073
EXT_VCPU_RATE = 0.100  # pricing.RDSExtendedYear12VCPUHour built-in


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

idle_amt = PG_T4G_SMALL * HOURS
rep_amt = MYSQL_T4G_SMALL * HOURS
ext_amt = 2 * EXT_VCPU_RATE * HOURS
cluster_amt = AURORA_PG_T4G_MEDIUM * HOURS

cluster_res = f"{cluster} (Aurora PostgreSQL, 1 instance(s))"
CHECKS = ("idle-rds", "idle-rds-replica", "rds-extended-support", "idle-db-cluster")
original = {}
ledger_keys = {}

orig_idle = one(before, "idle-rds", idle)
ledger_keys["idle-rds"] = orig_idle.get("key", idle)
original["idle-rds"] = orig_idle
if not orig_idle.get("priced") or not math.isclose(orig_idle.get("monthly_usd", 0), idle_amt, abs_tol=0.08):
    fail(f"idle-rds amount want {idle_amt:.4f} got {orig_idle.get('monthly_usd')}", before)
for k, v in {
    "db_instance": idle, "engine": "postgres", "class": "db.t4g.small", "multi_az": "false", "window_days": "1",
}.items():
    if orig_idle.get("facts", {}).get(k) != v:
        fail(f"idle-rds fact {k} want {v!r}", before)

orig_rep = one(before, "idle-rds-replica", rep)
ledger_keys["idle-rds-replica"] = orig_rep.get("key", rep)
original["idle-rds-replica"] = orig_rep
if not orig_rep.get("priced") or not math.isclose(orig_rep.get("monthly_usd", 0), rep_amt, abs_tol=0.08):
    fail(f"idle-rds-replica amount want {rep_amt:.4f} got {orig_rep.get('monthly_usd')}", before)
if orig_rep.get("facts", {}).get("replica_of") not in (rep_src, f"arn:aws:rds:{region}:123456789012:db:{rep_src}"):
    fail(f"idle-rds-replica replica_of got {orig_rep.get('facts', {}).get('replica_of')!r}", before)

orig_ext = one(before, "rds-extended-support", ext)
ledger_keys["rds-extended-support"] = orig_ext.get("key", orig_ext["resource"])
original["rds-extended-support"] = orig_ext
if not orig_ext.get("priced") or not math.isclose(orig_ext.get("monthly_usd", 0), ext_amt, abs_tol=0.08):
    fail(f"rds-extended-support amount want {ext_amt:.4f} got {orig_ext.get('monthly_usd')}", before)
if "12" not in (orig_ext.get("detail") or ""):
    fail("rds-extended-support expected major 12 in detail", before)

orig_cl = one(before, "idle-db-cluster", cluster)
ledger_keys["idle-db-cluster"] = orig_cl.get("key", cluster)
original["idle-db-cluster"] = orig_cl
if not orig_cl.get("priced") or not math.isclose(orig_cl.get("monthly_usd", 0), cluster_amt, abs_tol=0.08):
    fail(f"idle-db-cluster amount want {cluster_amt:.4f} got {orig_cl.get('monthly_usd')}", before)
if orig_cl.get("resource") != cluster_res:
    fail(f"idle-db-cluster resource want {cluster_res!r} got {orig_cl.get('resource')!r}", before)
for k, v in {"cluster": cluster, "engine": "aurora-postgresql", "storage": "standard", "window_days": "1"}.items():
    if orig_cl.get("facts", {}).get(k) != v:
        fail(f"idle-db-cluster fact {k} want {v!r}", before)
if cluster_w not in (orig_cl.get("facts", {}).get("members") or ""):
    fail("idle-db-cluster members must list writer", before)

for check in CHECKS:
    lk = ledger_keys[check]
    if not matches(partial, check, lk):
        fail(f"partial {check}: finding must remain", partial)
if partial.get("ledger", {}).get("this_run_fixes", 0) != 0:
    fail("partial: must not book", partial)

for check in CHECKS:
    lk = ledger_keys[check]
    if matches(fixed, check, lk):
        fail(f"fixed {check}: finding must be gone", fixed)

resolved = sorted(fixed.get("diff", {}).get("resolved") or [], key=lambda d: d.get("id", ""))
for check in CHECKS:
    if not any(d.get("id") == original[check].get("id") for d in resolved):
        fail(f"fixed {check}: missing from diff.resolved", fixed)

# Ledger: idle checks book on delete (diff_pro_test.go TestIdleUnjudgedBusyStoppedDeleted);
# rds-extended-support books when the instance upgrades; not rdsDeploymentCheck (rds_deployment_pro.go:17).
entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") in CHECKS}
if set(booked) != set(CHECKS):
    fail(f"ledger: want {set(CHECKS)} got {set(booked)}", fixed)
for check in CHECKS:
    e, f = booked[check], original[check]
    if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (f.get("id"), f.get("resource"), f.get("monthly_usd")):
        fail(f"ledger mismatch {check}: {e} vs {f}", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != len(CHECKS):
    fail(f"fixed: ledger must book {len(CHECKS)} fixes", fixed)

print(
    "E2E PASS (pro 11-29i): idle-rds, idle-rds-replica, rds-extended-support, idle-db-cluster"
)
PY
)