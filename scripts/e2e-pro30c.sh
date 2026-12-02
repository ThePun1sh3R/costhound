# Sourced by e2e-moto.sh after e2e-pro30b.sh. Team check off-hours for
# kinds "ec2" (non-prod On-Demand) and "redshift" (pausable warehouse).
# Unit tests use fake readers and skip the read-only guard, inventory joins
# and the ledger; this part runs the real binary against moto.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro30c.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro30c() {
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro30c'

  # --- off-hours kind ec2 (offhours_ec2.go / inventory/offhours_ec2.go):
  # running On-Demand, EBS root, non-prod env tag, not managed. Hour-by-hour
  # over 4 weeks: CPUUtilization Maximum and NetworkIn/Out Sum, Period 3600;
  # window [now truncated to the hour − 4 weeks, end). An hour is busy when
  # CPU > EC2IdlePeakBound (≤10%) or net > 1 MB; no CPU point = dark, not idle.
  # Idle all week is idle-ec2's. Neighbours: t4g.medium (Graviton) + gp3 root
  # keep ec2-graviton / gp2-to-gp3 / old-instance-type silent; busy daytime
  # CPU keeps idle-ec2 silent; spot-candidate is ASG/EKS/EMR only.
  vpc=$(p29 ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId')
  sub=$(p29 ec2 describe-subnets --filters Name=vpc-id,Values="$vpc" Name=availability-zone,Values="${region}a" \
    --query 'Subnets[0].SubnetId')
  ami=$(p29 ec2 describe-images --owners amazon --filters Name=architecture,Values=arm64 \
    'Name=name,Values=al2022-ami-*' --query "Images[?Platform!='windows'] | [0].ImageId")
  ec2_name=e2e-pro30c-ec2
  inst=$(p29 ec2 run-instances --image-id "$ami" --instance-type t4g.medium --count 1 --subnet-id "$sub" \
    --no-associate-public-ip-address \
    --block-device-mappings '[{"DeviceName":"/dev/xvda","Ebs":{"VolumeType":"gp3","VolumeSize":8,"DeleteOnTermination":true}}]' \
    --tag-specifications \
      "ResourceType=instance,Tags=[{Key=Name,Value=$ec2_name},{Key=e2e-fixture,Value=pro30c},{Key=env,Value=dev}]" \
      "ResourceType=volume,Tags=[{Key=Name,Value=$ec2_name-root},{Key=e2e-fixture,Value=pro30c}]" \
    --query 'Instances[0].InstanceId')

  # --- off-hours kind redshift (offhours.go offHoursRedshiftPlan): available, tagged non-prod,
  # Pausable (RA3/RG/DC2, in a VPC, automated snapshots on, no HSM).
  # DatabaseConnections Maximum, Period 3600, AWS/Redshift, dimension
  # ClusterIdentifier (loadOffHours). Idle all week is idle-redshift's.
  # A busy hour on each weekend day keeps idle-redshift silent in its
  # one-day lookback (-usage-days 0, inventory/usage.go:257-269 and
  # checks/offhours.go:87-89). No CPU/disk metrics for redshift-oversized.
  rs_vpc=$(p29 ec2 create-vpc --cidr-block 10.99.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro30c-rs-vpc},{Key=e2e-fixture,Value=pro30c}]" \
    --query Vpc.VpcId)
  rs_sub=$(p29 ec2 create-subnet --vpc-id "$rs_vpc" --cidr-block 10.99.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro30c-rs-sub},{Key=e2e-fixture,Value=pro30c}]" \
    --query Subnet.SubnetId)
  p29 redshift create-cluster-subnet-group --cluster-subnet-group-name e2e-pro30c-rs-subg \
    --description e2e-pro30c --subnet-ids "$rs_sub" --tags "$tag" > /dev/null
  rs=e2e-pro30c-rs
  p29 redshift create-cluster --cluster-identifier "$rs" --node-type ra3.xlplus \
    --number-of-nodes 2 --master-username e2e --master-user-password e2e-rs-pwd-1 \
    --cluster-subnet-group-name e2e-pro30c-rs-subg --tags "$tag" Key=env,Value=dev > /dev/null
  rs_arn="arn:aws:redshift:${region}:123456789012:cluster:${rs}"

  python3 - "$dir" "$inst" "$rs" <<'PY'
# Off-hours readers (inventory/offhours_ec2.go loadOffHoursEC2,
# inventory/offhours.go loadOffHours): end = now truncated to the hour,
# start = end - 4 weeks, Period 3600. EC2: CPUUtilization Maximum (+ optional
# NetworkIn/Out Sum; plant nothing for net → 0). Redshift: DatabaseConnections
# Maximum. Plant one point per hour from 4 weeks + 3 hours before now to 3
# hours after now. Busy Mon-Fri 08:00-19:59 UTC for both, plus 12:00 UTC
# on weekends for Redshift. An hour with no point is dark.
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

output, inst, rs = sys.argv[1:]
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


ec2_points, rs_points = [], []
at = first.replace(minute=0, second=0, microsecond=0)
while at <= last:
    busy = at.weekday() < 5 and 8 <= at.hour < 20
    # EC2: busy CPU above the ≤10% idle bound; idle still needs a datapoint.
    ec2_points.append(point("CPUUtilization", 40 if busy else 1, at, InstanceId=inst))
    rs_busy = busy or (at.weekday() >= 5 and at.hour == 12)
    rs_points.append(point("DatabaseConnections", 5 if rs_busy else 0, at, ClusterIdentifier=rs))
    at += timedelta(hours=1)
write_batches("offhours-ec2", ec2_points)
write_batches("offhours-rs", rs_points)
PY
  for batch in "$dir"/offhours-ec2-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/EC2 --metric-data "file://$batch" > /dev/null
  done
  for batch in "$dir"/offhours-rs-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/Redshift --metric-data "file://$batch" > /dev/null
  done

  scan_pro30c before

  p29 ec2 create-tags --resources "$inst" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 redshift create-tags --resource-name "$rs_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  ec2_tag=$(p29 ec2 describe-tags --filters "Name=resource-id,Values=$inst" "Name=key,Values=costhound-e2e" \
    --query 'Tags[0].Value')
  rs_tag=$(p29 redshift describe-tags --resource-name "$rs_arn" \
    --query 'TaggedResources[?Tag.Key==`costhound-e2e`].Tag.Value | [0]')
  if [[ -z "$rs_tag" || "$rs_tag" == None ]]; then
    rs_tag=$(p29 redshift describe-clusters --cluster-identifier "$rs" \
      --query 'Clusters[0].Tags[?Key==`costhound-e2e`].Value | [0]')
  fi
  scan_pro30c partial
  account=$(p29 sts get-caller-identity --query Account)
  partial_ledger="$dir/history/$account/ledger.json"
  if [[ -f $partial_ledger ]]; then
    cp "$partial_ledger" "$dir/partial-ledger.json"
  fi

  # Fix lines are EventBridge / Redshift scheduled actions (comments only);
  # this part applies an effect directly.
  # EC2: stop the instance. offHoursEC2s skips a non-running instance without
  # an Unjudged entry (offhours_ec2.go:33-34), so the prior finding resolves
  # and books (keepOffHoursParked drops it; Compare books).
  # Redshift: the paused cluster still gets hourly reads (inventory/offhours.go:170-180).
  # The seeded hours stay present, so newlyScheduled sees no six-hour gap.
  # The paused cluster is unjudged and parks (checks/offhours.go:64-84,122-139).
  p29 ec2 stop-instances --instance-ids "$inst" > /dev/null
  p29 redshift pause-cluster --cluster-identifier "$rs" > /dev/null
  ec2_state=$(p29 ec2 describe-instances --instance-ids "$inst" \
    --query 'Reservations[0].Instances[0].State.Name')
  rs_status=$(p29 redshift describe-clusters --cluster-identifier "$rs" \
    --query 'Clusters[0].ClusterStatus')

  scan_pro30c fixed
  if [[ -f "$dir/history/$account/ledger.json" ]]; then
    cp "$dir/history/$account/ledger.json" "$dir/fixed-ledger.json"
  fi

  # EC2 already booked at stop; terminate so nothing remains. Redshift delete
  # books the parked finding (offhours_pending_pro.go).
  p29 ec2 terminate-instances --instance-ids "$inst" > /dev/null
  p29 redshift delete-cluster --cluster-identifier "$rs" --skip-final-cluster-snapshot > /dev/null
  left_ec2=$(p29 ec2 describe-instances --instance-ids "$inst" \
    --query 'Reservations[0].Instances[0].State.Name')
  left_rs=$(p29 redshift describe-clusters --query "length(Clusters[?ClusterIdentifier=='$rs'])")
  [[ "$left_rs" == 0 ]] || { echo "e2e-pro30c: $rs still listed after delete: $left_rs"; exit 1; }

  scan_pro30c deleted

  python3 - "$dir" "$region" "$account" "$inst" "$rs" "$ec2_name" \
    "$ec2_tag" "$rs_tag" "$ec2_state" "$rs_status" "$left_ec2" <<'PY'
import json
import math
from datetime import datetime, timedelta, timezone
from pathlib import Path
import sys

(
    directory, region, account, inst, rs, ec2_name,
    ec2_tag, rs_tag, ec2_state, rs_status, left_ec2,
) = sys.argv[1:]
output = Path(directory)
hours = 730
# AmazonEC2 BoxUsage:t4g.medium (always in the fake; live us-east-1 list,
# checked 2026-11-29 in e2e-moto.sh). AmazonRedshift Node:ra3.xlplus
# (pro29o / TO VERIFY sticky for pro30c): $1.086 a node-hour.
ec2_hour = 0.0336
rs_node_hour = 1.086
rs_nodes = 2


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
def expected_off_plan(now, kind):
    end = now.astimezone(timezone.utc).replace(minute=0, second=0, microsecond=0)
    start = end - timedelta(hours=4 * 168)
    idle = []
    for s in range(168):
        t = start + timedelta(hours=s)
        busy = t.weekday() < 5 and 8 <= t.hour < 20
        if kind == "redshift" and t.weekday() >= 5 and t.hour == 12:
            busy = True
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
                        ("EC2", "DescribeInstances"), ("Redshift", "DescribeClusters")):
        # A paused, pausable warehouse still gets hourly CloudWatch reads.
        if ((run is deleted and service in ("CloudWatch", "Pricing"))
                or (run is fixed and service == "Pricing")):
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

if (ec2_tag, rs_tag) != ("partial", "partial"):
    fail(f"partial tags were not applied: {ec2_tag!r}, {rs_tag!r}", partial)
if ec2_state != "stopped":
    fail(f"fixture fix state: ec2={ec2_state!r}", fixed)
if rs_status != "paused":
    fail(f"fixture fix state: redshift={rs_status!r}", fixed)

now = datetime.now(timezone.utc)
ec2_idle, ec2_saved, ec2_windows = expected_off_plan(now, "ec2")
rs_idle, rs_saved, rs_windows = expected_off_plan(now, "redshift")
ec2_amount = ec2_hour * ec2_saved * hours / 168
rs_amount = rs_node_hour * rs_nodes * rs_saved * hours / 168
ec2_resource = f"ec2/{inst}"
rs_resource = f"redshift/{rs}"
ec2_label = f"{inst} ({ec2_name})"

# OffHoursSavingsPlans: Compute/EC2 Instance SP from pro29z is m7g family;
# t4g is uncovered. Redshift is not under Database SP.
priced = {
    "ec2": (
        ec2_resource, ec2_label, ec2_amount,
        {"kind": "ec2", "instance": inst, "instance_type": "t4g.medium",
         "platform": "Linux/UNIX", "weeks": "4", "idle_hours": str(ec2_idle),
         "saved_hours": str(ec2_saved), "windows": ec2_windows, "nonprod_tags": "env=dev"},
    ),
    "redshift": (
        rs_resource, rs, rs_amount,
        {"kind": "redshift", "cluster": rs, "node_type": "ra3.xlplus", "nodes": "2",
         "weeks": "4", "idle_hours": str(rs_idle),
         "saved_hours": str(rs_saved), "windows": rs_windows},
    ),
}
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
        if kind == "ec2":
            got_vcpus = (finding.get("facts") or {}).get("vcpus")
            if got_vcpus not in ("0", "2"):
                fail(f"off-hours ec2: unexpected vcpus {got_vcpus!r}", run)
            if "an active Compute or EC2 Instance Savings Plan" in (finding.get("why") or ""):
                fail(f"off-hours ec2: Compute/EC2 Instance SP must not cover t4g", run)
    finding_id = orig.get("id")
    if not finding_id or (again.get("id"), again.get("monthly_usd")) != (finding_id, orig.get("monthly_usd")):
        fail(f"off-hours {kind}: retagging changed the finding ID or amount", partial)
    originals[finding_id] = (kind, orig)
    if matches(fixed, check, resource):
        fail(f"off-hours {kind}: finding survived its fix", fixed)

# Neighbours that must stay silent on these fixtures.
silent = ("idle-ec2", "ec2-graviton", "gp2-to-gp3", "old-instance-type",
          "spot-candidate-nonprod", "idle-redshift", "redshift-oversized",
          "redshift-orphan-snapshot")
for run in (before, partial):
    for finding in run.get("findings") or []:
        labels = (finding.get("key", ""), finding.get("resource", ""), *(finding.get("facts") or {}).values())
        if finding.get("check") in silent and any(
            "e2e-pro30c-" in label or inst in label or rs in label
            for label in labels
        ):
            fail(f"unexpected neighbour {finding.get('check')} for fixture", run)

if len(originals) != 2:
    fail("before: fixture finding IDs must be distinct", before)
for run, expected_ids in ((before, originals), (partial, originals), (fixed, {}), (deleted, {})):
    for finding in run.get("findings") or []:
        labels = (finding.get("key", ""), finding.get("resource", ""), *(finding.get("facts") or {}).values())
        if finding.get("id") not in expected_ids and any(
            "e2e-pro30c-" in label or any(ref in label for ref in (inst, rs, ec2_name))
            for label in labels
        ):
            fail(f"unexpected fixture finding {finding.get('check')} for {finding.get('resource')}", run)

if (partial.get("ledger") or {}).get("this_run_fixes", 0) != 0:
    fail("partial: retagging must not book savings", partial)
partial_path = output / "partial-ledger.json"
if partial_path.exists() and any(e.get("id") in originals for e in (load_json(partial_path, partial) or [])):
    fail("partial: retagged fixture was present in the ledger", partial)

ec2_id = next(fid for fid, (kind, _) in originals.items() if kind == "ec2")
rs_id = next(fid for fid, (kind, _) in originals.items() if kind == "redshift")

# The ledger as the fixed scan left it (copied before the delete scan).
entries = load_json(output / "fixed-ledger.json", fixed) or []
parked = [str(p) for p in (fixed.get("parked") or [])]
fields = ("check", "region", "resource", "monthly_usd")

# EC2 stopped: resolves and books once (offhours_ec2.go:33-34 skips without Unjudged).
ec2_orig = originals[ec2_id][1]
ec2_key = ec2_orig.get("key")
hit = [f for f in resolved if f.get("id") == ec2_id]
if len(hit) != 1 or hit[0].get("monthly_usd") != ec2_orig.get("monthly_usd"):
    fail(f"ec2: expected one diff.resolved entry with the original amount after stop, got {hit}", fixed)
booked = [e for e in entries if e.get("id") == ec2_id]
if len(booked) != 1 or any(booked[0].get(field) != ec2_orig.get(field) for field in fields):
    fail(f"ec2: expected one matching ledger entry after stop, got {booked}", fixed)

# Redshift paused with all hours present: parks until deletion.
rs_key = originals[rs_id][1].get("key")
if any(f.get("id") == rs_id for f in resolved):
    fail("redshift: a pause with all hourly points present must park", fixed)
if any(e.get("id") == rs_id for e in entries):
    fail("redshift: a pause must not book", fixed)
if not any(rs_key in p for p in parked):
    fail(f"redshift: expected a parked entry for {rs_key}, got parked={parked}", fixed)
if not any(f.get("key") == rs_key for f in (fixed.get("pending_off_hours") or [])):
    fail(f"redshift: the parked finding must wait in pending_off_hours, got {fixed.get('pending_off_hours')}", fixed)
if (fixed.get("ledger") or {}).get("this_run_fixes", 0) != 1:
    fail(f"fixed: expected exactly one priced fix (ec2 stopped; redshift paused parks), got {(fixed.get('ledger') or {}).get('this_run_fixes')}", fixed)

# Deleted: redshift is gone, so the parked finding books once; ec2 is not booked again.
rs_orig = originals[rs_id][1]
gone = (deleted.get("diff") or {}).get("resolved") or []
hit = [f for f in gone if f.get("id") == rs_id]
if len(hit) != 1 or hit[0].get("monthly_usd") != rs_orig.get("monthly_usd"):
    fail(f"redshift: expected one diff.resolved entry with the original amount after the delete, got {hit}", deleted)
entries = load_json(output / "history" / account / "ledger.json", deleted) or []
for fid, orig in ((ec2_id, ec2_orig), (rs_id, rs_orig)):
    booked = [e for e in entries if e.get("id") == fid]
    if len(booked) != 1 or any(booked[0].get(field) != orig.get(field) for field in fields):
        fail(f"expected one matching ledger entry for {orig.get('key')}, got {booked}", deleted)
if (deleted.get("ledger") or {}).get("this_run_fixes", 0) != 1:
    fail(f"deleted: expected exactly one priced fix (the parked redshift), got {(deleted.get('ledger') or {}).get('this_run_fixes')}", deleted)
if deleted.get("pending_off_hours"):
    fail(f"deleted: nothing should stay pending, got {deleted.get('pending_off_hours')}", deleted)
if left_ec2 not in ("terminated", "shutting-down"):
    fail(f"ec2 terminate state: {left_ec2!r}", deleted)

print("E2E PASS (pro 11-30c): off-hours ec2, off-hours redshift")
PY
)
