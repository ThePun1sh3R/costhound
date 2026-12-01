# Sourced by e2e-moto.sh after e2e-pro30a.sh. Team check off-hours for
# kinds "rds" (standalone) and "aurora" (provisioned cluster, two members).
# Unit tests use fake readers and skip the read-only guard, inventory joins
# and the ledger; this part runs the real binary against moto.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro30b.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro30b() {
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro30b'

  # --- off-hours kind rds (offhours.go): available standalone (not a
  # replica/source, not Aurora, not RDS Custom; SQL Server Multi-AZ can't
  # stop). Needs OffHours read (Team), >=2 weeks hour-by-hour with the same
  # idle stretches of 6+ hours every week and at least one busy hour (idle
  # all week is idle-rds's). Window: [now truncated to the hour − 4 weeks,
  # end); Period 3600; DatabaseConnections Maximum; ConnectionAttempts and
  # IamDbAuthConnectionRequests Sum as activity (absent = 0; plant nothing).
  # Non-production env tag (same gate as EC2/ASG/ECS). Neighbours: db.r6g.large
  # + gp3 keeps rds-graviton, rds-old-class and gp2 silent; busy daytime
  # connections keep idle-rds silent; plant no CPU/memory so rds-oversized
  # stays silent (else report.go dbOther trims the off-hours amount).
  rds=e2e-pro30b-rds
  p29 rds create-db-instance --db-instance-identifier "$rds" --db-instance-class db.r6g.large \
    --engine postgres --engine-version 16.4 --allocated-storage 100 --storage-type gp3 \
    --master-username e2e --master-user-password e2e-password-1 --tags "$tag" Key=env,Value=dev > /dev/null
  rds_arn=$(p29 rds describe-db-instances --db-instance-identifier "$rds" --query 'DBInstances[0].DBInstanceArn')

  # --- off-hours kind aurora (offhours_aurora.go): available provisioned
  # Aurora cluster, not global / cross-Region / Limitless / Multi-AZ DB /
  # Serverless v2; every member provisioned. Same weekly shape, folded so an
  # hour is idle only when every member is idle. Neighbours: idle-db-cluster
  # needs idle all week (busy daytime keeps it silent); no Volume* metrics
  # so aurora-storage-config stays silent; no Serverless pause path.
  aurora=e2e-pro30b-aurora
  aurora_writer=e2e-pro30b-aurora-writer
  aurora_reader=e2e-pro30b-aurora-reader
  p29 rds create-db-cluster --db-cluster-identifier "$aurora" --engine aurora-postgresql \
    --engine-version 16.4 --engine-mode provisioned --master-username e2e \
    --master-user-password e2e-password-1 --tags "$tag" Key=env,Value=dev > /dev/null
  for member in "$aurora_writer" "$aurora_reader"; do
    p29 rds create-db-instance --db-instance-identifier "$member" --db-cluster-identifier "$aurora" \
      --engine aurora-postgresql --db-instance-class db.r6g.large --tags "$tag" > /dev/null
  done
  aurora_arn=$(p29 rds describe-db-clusters --db-cluster-identifier "$aurora" --query 'DBClusters[0].DBClusterArn')

  python3 - "$dir" "$rds" "$aurora_writer" "$aurora_reader" <<'PY'
# Off-hours reader (inventory/offhours.go loadOffHours): end = now truncated
# to the hour, start = end - 4 weeks, Period 3600, DatabaseConnections
# Maximum. Plant one point per hour per instance from 4 weeks + 3 hours
# before now to 3 hours after now (points after end are ignored). Busy
# (value 5) Mon-Fri 08:00-19:59 UTC; idle (value 0) every other hour. An
# hour with no point is dark, not idle. Plant nothing for ConnectionAttempts
# / IamDbAuthConnectionRequests (absent Sum = 0 activity).
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

output, rds, writer, reader = sys.argv[1:]
now = datetime.now(timezone.utc)
end = now.replace(minute=0, second=0, microsecond=0)
first = end - timedelta(hours=4 * 168 + 3)
last = now + timedelta(hours=3)


def point(metric, value, at, **dims):
    return {"MetricName": metric, "Value": value, "Unit": "Count",
            "Timestamp": at.isoformat(),
            "Dimensions": [{"Name": name, "Value": value} for name, value in dims.items()]}


def write_batches(prefix, points):
    for i in range(0, len(points), 1000):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i:i + 1000]))


points = []
at = first.replace(minute=0, second=0, microsecond=0)
while at <= last:
    busy = at.weekday() < 5 and 8 <= at.hour < 20
    value = 5 if busy else 0
    for ident in (rds, writer, reader):
        points.append(point("DatabaseConnections", value, at, DBInstanceIdentifier=ident))
    at += timedelta(hours=1)
write_batches("offhours", points)
PY
  for batch in "$dir"/offhours-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/RDS --metric-data "file://$batch" > /dev/null
  done

  scan_pro30b before

  p29 rds add-tags-to-resource --resource-name "$rds_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 rds add-tags-to-resource --resource-name "$aurora_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  rds_tag=$(p29 rds list-tags-for-resource --resource-name "$rds_arn" \
    --query 'TagList[?Key==`costhound-e2e`].Value | [0]')
  aurora_tag=$(p29 rds list-tags-for-resource --resource-name "$aurora_arn" \
    --query 'TagList[?Key==`costhound-e2e`].Value | [0]')
  # Fall back to Describe* TagList when ListTags is empty in moto.
  if [[ -z "$rds_tag" || "$rds_tag" == None ]]; then
    rds_tag=$(p29 rds describe-db-instances --db-instance-identifier "$rds" \
      --query 'DBInstances[0].TagList[?Key==`costhound-e2e`].Value | [0]')
  fi
  if [[ -z "$aurora_tag" || "$aurora_tag" == None ]]; then
    aurora_tag=$(p29 rds describe-db-clusters --db-cluster-identifier "$aurora" \
      --query 'DBClusters[0].TagList[?Key==`costhound-e2e`].Value | [0]')
  fi
  scan_pro30b partial
  account=$(p29 sts get-caller-identity --query Account)
  partial_ledger="$dir/history/$account/ledger.json"
  if [[ -f $partial_ledger ]]; then
    cp "$partial_ledger" "$dir/partial-ledger.json"
  fi

  # Fix lines are EventBridge schedules (comments only); this part applies
  # an effect directly. The RDS instance is stopped: a stop is not the
  # schedule, so its prior finding parks (offhours.go rds loop: an Unjudged
  # entry for a non-candidate instance). The Aurora cluster is deleted (its
  # members first): gone, so its finding resolves and books once. A stopped
  # Aurora cluster parks too (offhours_aurora.go, unit-tested).
  # The parked RDS finding stays in pending_off_hours, so deleting the
  # stopped instance on the next scan books it (report/offhours_pending_pro.go).
  p29 rds stop-db-instance --db-instance-identifier "$rds" > /dev/null
  p29 rds delete-db-instance --db-instance-identifier "$aurora_writer" > /dev/null
  p29 rds delete-db-instance --db-instance-identifier "$aurora_reader" > /dev/null
  p29 rds delete-db-cluster --db-cluster-identifier "$aurora" --skip-final-snapshot > /dev/null
  rds_status=$(p29 rds describe-db-instances --db-instance-identifier "$rds" \
    --query 'DBInstances[0].DBInstanceStatus')
  aurora_status=$(p29 rds describe-db-clusters --query "length(DBClusters[?DBClusterIdentifier=='$aurora'])")

  scan_pro30b fixed
  if [[ -f "$dir/history/$account/ledger.json" ]]; then
    cp "$dir/history/$account/ledger.json" "$dir/fixed-ledger.json"
  fi

  p29 rds delete-db-instance --db-instance-identifier "$rds" --skip-final-snapshot > /dev/null
  left=$(p29 rds describe-db-instances --query "length(DBInstances[?DBInstanceIdentifier=='$rds'])")
  [[ "$left" == 0 ]] || { echo "e2e-pro30b: $rds still listed after delete: $left"; exit 1; }

  scan_pro30b deleted

  python3 - "$dir" "$region" "$account" "$rds" "$aurora" "$aurora_writer" "$aurora_reader" \
    "$rds_tag" "$aurora_tag" "$rds_status" "$aurora_status" <<'PY'
import json
import math
from datetime import datetime, timedelta, timezone
from pathlib import Path
import sys

(
    directory, region, account, rds, aurora, writer, reader,
    rds_tag, aurora_tag, rds_status, aurora_status,
) = sys.argv[1:]
output = Path(directory)
hours = 730
# AmazonRDS us-east-1 On-Demand rows the fake serves (postgres matches
# pricing/rds.go and pro29d; Aurora large TO VERIFY vs live Price List —
# BUILD-LOG / chats record Aurora PostgreSQL db.r6g.large Standard $0.26).
rds_hour = 0.225
aurora_member_hour = 0.26


def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} skipped={run.get('skipped')} "
        f"parked={run.get('parked')} unjudged={run.get('unjudged')}"
    )


def load_json(path, run):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError) as exc:
        fail(f"could not read {path}: {exc}", run)


def matches(run, check, resource):
    return [
        f for f in (run.get("findings") or [])
        if f.get("check") == check and f.get("region") == region
        and (f.get("key") or f.get("resource")) == resource
    ]


def one(run, check, resource):
    got = matches(run, check, resource)
    if len(got) != 1:
        fail(f"expected one {check} for {resource!r}, got {len(got)}", run)
    return got[0]


# Independent expected idle stretches from the same UTC pattern the planter uses
# (offhours.go offHoursPlan / OffHoursMinRun=6 / OffHoursMargin=2).
def expected_off_plan(now):
    end = now.astimezone(timezone.utc).replace(minute=0, second=0, microsecond=0)
    start = end - timedelta(hours=4 * 168)
    idle = []
    for s in range(168):
        t = start + timedelta(hours=s)
        busy = t.weekday() < 5 and 8 <= t.hour < 20
        idle.append(not busy)
    start_busy = next((i for i, v in enumerate(idle) if not v), None)
    if start_busy is None:
        runs = [(0, 168)]
    else:
        runs = []
        open_from = None
        for k in range(1, 169):
            s = (start_busy + k) % 168
            if not idle[s]:
                open_from = None
            elif open_from is None:
                open_from = s
                runs.append([s, 1])
            else:
                runs[-1][1] += 1
    day_names = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")

    def fmt(t):
        return f"{day_names[t.weekday()]} {t.strftime('%H:%M')}"

    def week_hour(t):
        return t.weekday() * 24 + t.hour

    stretches = []
    for frm, length in runs:
        if length < 6:
            continue
        from_t = start + timedelta(hours=frm)
        to_t = start + timedelta(hours=frm + length)
        stretches.append((week_hour(from_t), length, f"{fmt(from_t)}-{fmt(to_t)}"))
    # Sort Monday-first like offPlan.windows (offhours.go weekHour).
    stretches.sort(key=lambda row: row[0])
    idle_hours = sum(length for _, length, _ in stretches)
    saved = sum(length - 2 for _, length, _ in stretches)
    windows = [label for _, _, label in stretches]
    if len(windows) > 5:
        windows = windows[:5] + [f"and {len(windows) - 5} more"]
    return idle_hours, saved, ", ".join(windows) + " (UTC)"


before, partial, fixed, deleted = (load_json(output / f"{name}.json", {}) for name in ("before", "partial", "fixed", "deleted"))
for run in (before, partial, fixed, deleted):
    if (run.get("plan") != "team" or run.get("regions") != [region]
            or run.get("account") != account):
        fail(f"plan/regions/account: {run.get('plan')} {run.get('regions')} {run.get('account')}", run)
    if any(skip.get("what") == "pricing:GetProducts" for skip in (run.get("skipped") or [])):
        fail("Price List read failed", run)
    calls = (run.get("run") or {}).get("calls") or []
    for service, op in (("CloudWatch", "GetMetricData"), ("Pricing", "GetProducts"),
                        ("RDS", "DescribeDBInstances"), ("RDS", "DescribeDBClusters")):
        if (run is fixed or run is deleted) and service in ("CloudWatch", "Pricing"):
            continue
        reads = [c for c in calls if (c.get("service"), c.get("operation"), c.get("region")) == (service, op, region)]
        if not reads and service in ("CloudWatch", "Pricing"):
            reads = [c for c in calls if c.get("operation") == op]
        if not any(c.get("outcome") == "ok" for c in reads):
            fail(f"expected successful {service} {op} through the read-only guard, got {reads}", run)
    for call in calls:
        if call.get("outcome") == "refused" or not call.get("operation", "").startswith(
            ("Describe", "List", "Get", "Head", "BatchGet", "Lookup", "Search")
        ):
            fail(f"unexpected AWS call from scan: {call}", run)

if (rds_tag, aurora_tag) != ("partial", "partial"):
    fail(f"partial tags were not applied: {rds_tag!r}, {aurora_tag!r}", partial)
if (rds_status, aurora_status) != ("stopped", "0"):
    fail(f"fixture fix state: rds={rds_status!r}, aurora={aurora_status!r}", fixed)

now = datetime.now(timezone.utc)
idle_hours, saved_hours, windows = expected_off_plan(now)
rds_amount = rds_hour * saved_hours * hours / 168
aurora_amount = (aurora_member_hour + aurora_member_hour) * saved_hours * hours / 168
rds_resource = f"rds/{rds}"
aurora_resource = f"aurora/{aurora}"
aurora_name = f"{aurora} (Aurora cluster, 2 instances)"

# OffHoursSavingsPlans (offhours.go): Database SP only for generation 7+;
# r6g is generation 6. An EC2 Instance Savings Plan from pro29z does not
# cover RDS/Aurora. Expect priced + medium either alone or after 29z.
priced = {
    "rds": (
        rds_resource, rds, rds_amount,
        {"kind": "rds", "db_instance": rds, "engine": "postgres", "class": "db.r6g.large",
         "multi_az": "false", "weeks": "4", "idle_hours": str(idle_hours),
         "saved_hours": str(saved_hours), "windows": windows},
    ),
    "aurora": (
        aurora_resource, aurora_name, aurora_amount,
        {"kind": "aurora", "cluster": aurora, "engine": "aurora-postgresql",
         "weeks": "4", "idle_hours": str(idle_hours),
         "saved_hours": str(saved_hours), "windows": windows},
    ),
}
member_orders = {f"{writer} {reader}", f"{reader} {writer}"}
originals = {}
resolved = (fixed.get("diff") or {}).get("resolved") or []
for kind, (resource, name, amount, facts) in priced.items():
    check = "off-hours"
    orig = one(before, check, resource)
    again = one(partial, check, resource)
    for run, finding in ((before, orig), (partial, again)):
        if not finding.get("priced") or not math.isclose(finding.get("monthly_usd", 0), amount, abs_tol=0.01):
            fail(f"off-hours {kind}: expected ${amount:.2f}/mo, got {finding.get('monthly_usd')}", run)
        if finding.get("resource") != name or finding.get("confidence") != "medium":
            fail(f"off-hours {kind}: unexpected name/confidence {finding.get('resource')!r} {finding.get('confidence')!r}", run)
        for field, value in facts.items():
            if (finding.get("facts") or {}).get(field) != value:
                fail(f"off-hours {kind}: expected fact {field}={value!r}, got {(finding.get('facts') or {}).get(field)!r}", run)
        if kind == "aurora":
            got_members = (finding.get("facts") or {}).get("members")
            got_classes = (finding.get("facts") or {}).get("classes")
            if got_members not in member_orders or got_classes != "db.r6g.large db.r6g.large":
                fail(f"off-hours aurora: members/classes {got_members!r} {got_classes!r}", run)
        # The why always names "a Reserved Instance or a Database Savings Plan
        # anywhere in the Organization" (the generic caveat); coverage would
        # say "an active Database Savings Plan" (OffHoursSavingsPlans).
        if "an active Database Savings Plan" in (finding.get("why") or ""):
            fail(f"off-hours {kind}: Database SP must not apply to r6g (gen 6)", run)
    finding_id = orig.get("id")
    if not finding_id or (again.get("id"), again.get("monthly_usd")) != (finding_id, orig.get("monthly_usd")):
        fail(f"off-hours {kind}: retagging changed the finding ID or amount", partial)
    originals[finding_id] = (kind, orig)
    if matches(fixed, check, resource):
        fail(f"off-hours {kind}: finding survived its stop", fixed)

# Neighbours that must stay silent on these fixtures.
silent = ("idle-rds", "idle-db-cluster", "rds-oversized", "rds-graviton", "rds-old-class",
          "aurora-storage-config", "aurora-serverless-pause", "rds-multiaz-nonprod",
          "gp2-to-gp3", "rds-piops-to-gp3")
for run in (before, partial):
    for finding in run.get("findings") or []:
        labels = (finding.get("key", ""), finding.get("resource", ""), *(finding.get("facts") or {}).values())
        if finding.get("check") in silent and any(
            "e2e-pro30b-" in label or rds in label or aurora in label
            for label in labels
        ):
            fail(f"unexpected neighbour {finding.get('check')} for fixture", run)

if len(originals) != 2:
    fail("before: fixture finding IDs must be distinct", before)
for run, expected_ids in ((before, originals), (partial, originals), (fixed, {}), (deleted, {})):
    for finding in run.get("findings") or []:
        labels = (finding.get("key", ""), finding.get("resource", ""), *(finding.get("facts") or {}).values())
        if finding.get("id") not in expected_ids and any(
            "e2e-pro30b-" in label or any(ref in label for ref in (rds, aurora, writer, reader))
            for label in labels
        ):
            fail(f"unexpected fixture finding {finding.get('check')} for {finding.get('resource')}", run)

if (partial.get("ledger") or {}).get("this_run_fixes", 0) != 0:
    fail("partial: retagging must not book savings", partial)
partial_path = output / "partial-ledger.json"
if partial_path.exists() and any(e.get("id") in originals for e in (load_json(partial_path, partial) or [])):
    fail("partial: retagged fixture was present in the ledger", partial)

aurora_id = next(fid for fid, (kind, _) in originals.items() if kind == "aurora")
rds_id = next(fid for fid, (kind, _) in originals.items() if kind == "rds")
ids = {"aurora": aurora_id, "rds": rds_id}

# The ledger as the fixed scan left it (copied before the delete scan).
entries = load_json(output / "fixed-ledger.json", fixed) or []
parked = [str(p) for p in (fixed.get("parked") or [])]
fields = ("check", "region", "resource", "monthly_usd")

# RDS stopped: parks, nothing books (offhours.go rds loop, `if !newlyScheduled(h)`).
rds_key = originals[rds_id][1].get("key")
if any(f.get("id") == rds_id for f in resolved):
    fail("rds: a stop must park, not resolve", fixed)
if any(e.get("id") == rds_id for e in entries):
    fail("rds: a stop must not book", fixed)
if not any(rds_key in p for p in parked):
    fail(f"rds: expected a parked entry for {rds_key}, got parked={parked}", fixed)

# Aurora deleted: resolves and books once with the original id and amount.
aurora_orig = originals[aurora_id][1]
hit = [f for f in resolved if f.get("id") == aurora_id]
if len(hit) != 1 or hit[0].get("monthly_usd") != aurora_orig.get("monthly_usd"):
    fail(f"aurora: expected one diff.resolved entry with the original amount, got {hit}", fixed)
booked = [e for e in entries if e.get("id") == aurora_id]
if len(booked) != 1 or any(booked[0].get(field) != aurora_orig.get(field) for field in fields):
    fail(f"aurora: expected one matching ledger entry, got {booked}", fixed)
if (fixed.get("ledger") or {}).get("this_run_fixes", 0) != 1:
    fail(f"fixed: expected exactly one priced fix (aurora deleted; rds stopped parks), got {(fixed.get('ledger') or {}).get('this_run_fixes')}", fixed)

if not any(f.get("key") == rds_key for f in (fixed.get("pending_off_hours") or [])):
    fail(f"rds: the parked finding must wait in pending_off_hours, got {fixed.get('pending_off_hours')}", fixed)

# Deleted: the stopped instance is gone, so the parked finding books once
# with its original id and amount; aurora is not booked again.
rds_orig = originals[rds_id][1]
gone = (deleted.get("diff") or {}).get("resolved") or []
hit = [f for f in gone if f.get("id") == rds_id]
if len(hit) != 1 or hit[0].get("monthly_usd") != rds_orig.get("monthly_usd"):
    fail(f"rds: expected one diff.resolved entry with the original amount after the delete, got {hit}", deleted)
entries = load_json(output / "history" / account / "ledger.json", deleted) or []
for fid, orig in ((rds_id, rds_orig), (aurora_id, aurora_orig)):
    booked = [e for e in entries if e.get("id") == fid]
    if len(booked) != 1 or any(booked[0].get(field) != orig.get(field) for field in fields):
        fail(f"expected one matching ledger entry for {orig.get('key')}, got {booked}", deleted)
if (deleted.get("ledger") or {}).get("this_run_fixes", 0) != 1:
    fail(f"deleted: expected exactly one priced fix (the parked rds), got {(deleted.get('ledger') or {}).get('this_run_fixes')}", deleted)
if deleted.get("pending_off_hours"):
    fail(f"deleted: nothing should stay pending, got {deleted.get('pending_off_hours')}", deleted)

print("E2E PASS (pro 11-30b): off-hours rds, off-hours aurora")
PY
)
