# Sourced by e2e-moto.sh. Checks: fast-snapshot-restore, idle-accelerator,
# unused-capacity-reservation. Moto 5.2.5 has no DescribeFastSnapshotRestores
# or Capacity Reservation APIs; e2e-moto.sh serves those from pro30a_dispatch.
# idle-accelerator reuses the pro29w Global Accelerator fake (extended for
# e2e-pro30a- names): an accelerator with no listeners routes nothing, so
# quiet-accelerator (needs Endpoints>0) stays silent on the same resource.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro30a.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro30a() {
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 14 \
      -min-usd 0 -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro30a'
  zone="${region}a"

  # --- fast-snapshot-restore (hygiene.go): any DescribeFastSnapshotRestores
  # row in enabling/optimizing/enabled becomes a finding. No tag, age,
  # attachment or metric gate. Price is pricing.FastSnapshotRestoreHour
  # (0.75) * AZ count * 730 — not the Price List. Neighbours: keep the
  # source volume gp3 and delete it after the snapshot so unattached-ebs /
  # gp2-to-gp3 stay quiet; a brand-new snapshot is under -snapshot-age 90
  # so old-snapshots stays quiet too.
  vol=$(p29 ec2 create-volume --availability-zone "$zone" --size 8 --volume-type gp3 \
    --tag-specifications 'ResourceType=volume,Tags=[{Key=Name,Value=e2e-pro30a-vol},{Key=e2e-fixture,Value=pro30a}]' \
    --query VolumeId)
  snap=$(p29 ec2 create-snapshot --volume-id "$vol" --description e2e-pro30a-fsr \
    --tag-specifications 'ResourceType=snapshot,Tags=[{Key=Name,Value=e2e-pro30a-fsr},{Key=e2e-fixture,Value=pro30a}]' \
    --query SnapshotId)
  p29 ec2 delete-volume --volume-id "$vol" > /dev/null
  # Shim: moto has no EnableFastSnapshotRestores (e2e-moto.sh pro30a_fsr_xml).
  p29 ec2 enable-fast-snapshot-restores --source-snapshot-ids "$snap" \
    --availability-zones "$zone" > /dev/null

  # --- idle-accelerator (accelerator.go): DEPLOYED, age >= 1 day, and either
  # disabled or listeners/groups/endpoints == 0. Quiet-accelerator needs
  # Enabled + Endpoints>0 + health reporting with zero flows (accelerator_pro.go),
  # so a bare enabled accelerator with no listeners trips idle only. Created
  # is backdated 30d by the pro29w GA fake. Price: pricing.AcceleratorHour
  # 0.025 * 730. No CloudWatch window (gaQueries skips Endpoints==0).
  ga_name=e2e-pro30a-accel
  ga_arn=$(q --region us-west-2 globalaccelerator create-accelerator --name "$ga_name" --enabled \
    --tags Key=e2e-fixture,Value=pro30a --idempotency-token e2e-pro30a-accel \
    --query Accelerator.AcceleratorArn)
  ga_id=${ga_arn##*/}

  # --- unused-capacity-reservation (capacity.go + capacity_pro.go): active,
  # Billed, Owned, not a capacity-block / fleet / Outpost, Start set, unused
  # > 0. Pro path: UsedInstanceCount Maximum over [now-14*24h, now) Period
  # 86400 (capacityQueries / statMetrics); age >= 14d and reporting (>=13
  # points) for proof. Targeted (not open) for medium before the account's
  # EC2 Instance Savings Plan from pro29z lowers it to low
  # (CapacitySavingsPlans). Price List AmazonEC2 UnusedCapacityReservation
  # UnusedBox:m5.large (else pricing.EC2 m5.large 0.096 "at least"). Current
  # type, no instance launched into it: no ec2-graviton / old-instance-type.
  # Shim: moto 500s Capacity Reservation calls (pro30a_cr_xml).
  cr_id=$(p29 ec2 create-capacity-reservation --instance-type m5.large \
    --instance-platform Linux/UNIX --availability-zone "$zone" --instance-count 1 \
    --instance-match-criteria targeted \
    --tag-specifications 'ResourceType=capacity-reservation,Tags=[{Key=Name,Value=e2e-pro30a-cr},{Key=e2e-fixture,Value=pro30a}]' \
    --query CapacityReservation.CapacityReservationId)

  python3 - "$dir" "$cr_id" <<'PY'
# Capacity reader (tail.go capacityQueries + usage.go statMetrics): window
# [now - 14*24h, now), Period 86400, UsedInstanceCount Maximum. Plant one
# zero per day (published whether used or not); need >=13 points for
# reporting (markIdleReporting). Keep stamps >=2h inside the window.
# Fast Snapshot Restore and idle-accelerator plant nothing.
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import sys

output, cr_id = sys.argv[1:]
now = datetime.now(timezone.utc)
# One point per daily period, each >=2h inside [now-14*24h, now).
stamps = [now - timedelta(hours=2) - timedelta(days=d) for d in range(14)]
points = [
    {"MetricName": "UsedInstanceCount", "Value": 0, "Unit": "Count",
     "Timestamp": stamp.isoformat(),
     "Dimensions": [{"Name": "CapacityReservationId", "Value": cr_id}]}
    for stamp in stamps
]
Path(output, "cr.json").write_text(json.dumps(points))
PY
  p29 cloudwatch put-metric-data --namespace AWS/EC2CapacityReservations \
    --metric-data "file://$dir/cr.json" > /dev/null

  scan_pro30a before

  p29 ec2 create-tags --resources "$snap" --tags Key=costhound-e2e,Value=partial > /dev/null
  q --region us-west-2 globalaccelerator tag-resource --resource-arn "$ga_arn" \
    --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 ec2 create-tags --resources "$cr_id" --tags Key=costhound-e2e,Value=partial > /dev/null
  snap_tag=$(p29 ec2 describe-snapshots --snapshot-ids "$snap" \
    --query 'Snapshots[0].Tags[?Key==`costhound-e2e`].Value | [0]')
  ga_tag=$(q --region us-west-2 globalaccelerator list-tags-for-resource --resource-arn "$ga_arn" \
    --query 'Tags[?Key==`costhound-e2e`].Value | [0]')
  cr_tag=$(p29 ec2 describe-capacity-reservations --capacity-reservation-ids "$cr_id" \
    --query 'CapacityReservations[0].Tags[?Key==`costhound-e2e`].Value | [0]')
  scan_pro30a partial
  account=$(p29 sts get-caller-identity --query Account)
  partial_ledger="$dir/history/$account/ledger.json"
  if [[ -f $partial_ledger ]]; then
    cp "$partial_ledger" "$dir/partial-ledger.json"
  fi

  # fast-snapshot-restore Fix (hygiene.go): disable-fast-snapshot-restores.
  p29 ec2 disable-fast-snapshot-restores --source-snapshot-ids "$snap" \
    --availability-zones "$zone" > /dev/null
  fsr_left=$(p29 ec2 describe-fast-snapshot-restores \
    --filters "Name=snapshot-id,Values=$snap" \
    --query "length(FastSnapshotRestores[?State=='enabled' || State=='optimizing' || State=='enabling'])")

  # idle-accelerator Fix lines are comments only (accelerator.go); apply the
  # same order quiet-accelerator uses: disable, then delete (no listeners).
  q --region us-west-2 globalaccelerator update-accelerator --accelerator-arn "$ga_arn" --no-enabled > /dev/null
  q --region us-west-2 globalaccelerator delete-accelerator --accelerator-arn "$ga_arn" > /dev/null
  ga_left=$(q --region us-west-2 globalaccelerator list-accelerators \
    --query "length(Accelerators[?AcceleratorArn=='$ga_arn'])")

  # unused-capacity-reservation Fix (capacity.go): with keep==0 only cancel
  # is offered (no modify --instance-count). Shim retains cancel.
  p29 ec2 cancel-capacity-reservation --capacity-reservation-id "$cr_id" > /dev/null
  cr_left=$(p29 ec2 describe-capacity-reservations --capacity-reservation-ids "$cr_id" \
    --query 'length(CapacityReservations[?State==`active`])')

  scan_pro30a fixed

  python3 - "$dir" "$region" "$account" "$snap" "$zone" "$ga_name" "$ga_arn" "$ga_id" \
    "$cr_id" "$snap_tag" "$ga_tag" "$cr_tag" "$fsr_left" "$ga_left" "$cr_left" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    directory, region, account, snap, zone, ga_name, ga_arn, ga_id,
    cr_id, snap_tag, ga_tag, cr_tag, fsr_left, ga_left, cr_left,
) = sys.argv[1:]
output = Path(directory)
ga_resource = f"{ga_id} ({ga_name})"
hours = 730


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


def matches(run, check, resource, finding_region=None):
    want_region = region if finding_region is None else finding_region
    return [
        f for f in (run.get("findings") or [])
        if f.get("check") == check and f.get("region") == want_region
        and (f.get("key") or f.get("resource")) == resource
    ]


def one(run, check, resource, finding_region=None):
    got = matches(run, check, resource, finding_region)
    if len(got) != 1:
        fail(f"expected one {check} for {resource!r}, got {len(got)}", run)
    return got[0]


before, partial, fixed = (load_json(output / f"{name}.json", {}) for name in ("before", "partial", "fixed"))
list_reads = (
    ("EC2", "DescribeFastSnapshotRestores"),
    ("EC2", "DescribeCapacityReservations"),
    ("CloudWatch", "GetMetricData"),
    ("Pricing", "GetProducts"),
)
ga_reads = (("GlobalAccelerator", "ListAccelerators"),)
for run in (before, partial, fixed):
    if (run.get("plan") != "team" or run.get("regions") != [region]
            or run.get("account") != account):
        fail(f"plan/regions/account: {run.get('plan')} {run.get('regions')} {run.get('account')}", run)
    if any(skip.get("what") == "pricing:GetProducts" for skip in (run.get("skipped") or [])):
        fail("Price List read failed", run)
    for what in ("ec2:DescribeFastSnapshotRestores", "ec2:DescribeCapacityReservations"):
        if any(skip.get("what") == what for skip in (run.get("skipped") or [])):
            fail(f"required read skipped: {what}", run)
    calls = (run.get("run") or {}).get("calls") or []
    for service, op in list_reads + ga_reads:
        # The fixed scan has no reservation and no snapshot restore left, so
        # nothing makes it read metrics or prices: require those reads only
        # while the fixtures exist.
        if run is fixed and service in ("CloudWatch", "Pricing"):
            continue
        if service == "GlobalAccelerator":
            reads = [c for c in calls if (c.get("service"), c.get("operation")) == (service, op)
                     or (c.get("operation") == op and "globalaccelerator" in (c.get("service") or "").lower())]
            if not reads:
                reads = [c for c in calls if c.get("operation") == op]
        else:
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

if (snap_tag, ga_tag, cr_tag) != ("partial",) * 3:
    fail(f"partial tags were not applied: {snap_tag!r}, {ga_tag!r}, {cr_tag!r}", partial)
if (fsr_left, ga_left, cr_left) != ("0", "0", "0"):
    fail(f"fixture fix state: FSR left={fsr_left!r}, GA left={ga_left!r}, CR active={cr_left!r}", fixed)

# Amounts: FSR = 1 AZ * pricing.FastSnapshotRestoreHour 0.75 * 730.
# idle-accelerator = pricing.AcceleratorHour 0.025 * 730.
# unused-capacity-reservation = 1 * AmazonEC2 UnusedBox:m5.large 0.096
# (TO VERIFY vs live Price List; matches pricing/ec2_table.go) * 730.
priced = {
    "fast-snapshot-restore": (
        snap, region, snap, 1 * 0.75 * hours, "high",
        {"snapshot": snap, "azs": zone},
        "Fast Snapshot Restore is on in 1 AZ",
        "EC2 DescribeFastSnapshotRestores: enabled in " + zone,
        f"aws ec2 disable-fast-snapshot-restores --region {region} --source-snapshot-ids {snap} --availability-zones {zone}",
    ),
    "idle-accelerator": (
        ga_id, "global", ga_resource, 0.025 * hours, "medium",
        {"accelerator": ga_name, "state": "enabled", "listeners": "0", "endpoints": "0"},
        "no listener, so it routes nothing",
        "Global Accelerator (us-west-2): status DEPLOYED",
        "# deleting releases its static IP addresses for good",
    ),
    "unused-capacity-reservation": (
        # medium alone; low when an EC2 Instance Savings Plan could cover it
        # (capacity_pro.go): part 29z plants one, so the full suite sees low.
        cr_id, region, f"{cr_id} (m5.large, {zone})", 1 * 0.096 * hours, ("medium", "low"),
        {"capacity_reservation": cr_id, "instance_type": "m5.large", "platform": "Linux/UNIX",
         "tenancy": "default", "az": zone, "total": "1", "unused": "1", "match": "targeted",
         "ends": "never", "window_days": "14"},
        "never used once in the last 14 days",
        "CloudWatch AWS/EC2CapacityReservations UsedInstanceCount over 14 days",
        f"# or, if nothing needs it: aws ec2 cancel-capacity-reservation --region {region} --capacity-reservation-id {cr_id}",
    ),
}
originals = {}
resolved = (fixed.get("diff") or {}).get("resolved") or []
for check, (resource, finding_region, name, amount, confidence, facts, detail, evidence, fix) in priced.items():
    orig = one(before, check, resource, finding_region)
    again = one(partial, check, resource, finding_region)
    for run, finding in ((before, orig), (partial, again)):
        if not finding.get("priced") or not math.isclose(finding.get("monthly_usd", 0), amount, abs_tol=0.01):
            fail(f"{check}: expected ${amount:.2f}/mo, got {finding.get('monthly_usd')}", run)
        want_conf = confidence if isinstance(confidence, tuple) else (confidence,)
        if finding.get("resource") != name or finding.get("confidence") not in want_conf or detail not in finding.get("detail", ""):
            fail(f"{check}: unexpected fixture name, confidence or detail", run)
        if not any(evidence in entry for entry in (finding.get("evidence") or [])):
            fail(f"{check}: expected evidence containing {evidence!r}", run)
        if not any(entry.startswith(fix) for entry in (finding.get("fix") or [])):
            fail(f"{check}: expected fix starting with {fix!r}", run)
        for field, value in facts.items():
            if (finding.get("facts") or {}).get(field) != value:
                fail(f"{check}: expected fact {field}={value!r}", run)
    # CapacitySavingsPlans (capacity_pro.go:37-53): the why names a Savings
    # Plan either way (medium alone, low after part 29z's plan).
    if check == "unused-capacity-reservation":
        if "Savings Plan" not in (orig.get("why") or ""):
            fail("unused-capacity-reservation: expected Savings Plan confidence note", before)
    finding_id = orig.get("id")
    if not finding_id or (again.get("id"), again.get("monthly_usd")) != (finding_id, orig.get("monthly_usd")):
        fail(f"{check}: retagging changed the finding ID or amount", partial)
    originals[finding_id] = orig
    if matches(fixed, check, resource, finding_region):
        fail(f"{check}: finding survived its fix", fixed)
    rows = [f for f in resolved if f.get("id") == finding_id]
    if len(rows) != 1 or rows[0].get("monthly_usd") != orig.get("monthly_usd"):
        fail(f"{check}: expected one matching diff.resolved entry, got {rows}", fixed)

# Overlap: this fixture has Endpoints==0, so quiet-accelerator must stay silent.
if any(f.get("check") == "quiet-accelerator" and (f.get("key") == ga_id or ga_id in (f.get("resource") or ""))
       for f in (before.get("findings") or []) + (partial.get("findings") or [])):
    fail("quiet-accelerator must stay silent on the no-listener idle fixture", before)

if len(originals) != len(priced):
    fail("before: fixture finding IDs must be distinct", before)
for run, expected in ((before, originals), (partial, originals), (fixed, {})):
    for finding in run.get("findings") or []:
        labels = (finding.get("key", ""), finding.get("resource", ""), *(finding.get("facts") or {}).values())
        if finding.get("id") not in expected and any(
            "e2e-pro30a-" in label or any(ref in label for ref in (snap, ga_arn, ga_id, cr_id))
            for label in labels
        ):
            fail(f"unexpected fixture finding {finding.get('check')} for {finding.get('resource')}", run)

if (partial.get("ledger") or {}).get("this_run_fixes", 0) != 0:
    fail("partial: retagging must not book savings", partial)
partial_path = output / "partial-ledger.json"
if partial_path.exists() and any(e.get("id") in originals for e in (load_json(partial_path, partial) or [])):
    fail("partial: retagged fixture was present in the ledger", partial)
if (fixed.get("ledger") or {}).get("this_run_fixes", 0) != len(priced):
    fail(f"fixed: expected {len(priced)} priced fixes", fixed)

# Readable disappearance books the original finding (diff_pro.go:226;
# ledger_pro.go:168,178,207). FSR disable, GA delete and CR cancel all drop
# the resource from the next inventory, so none of them park.
entries = load_json(output / "history" / account / "ledger.json", fixed) or []
for finding_id, orig in originals.items():
    booked = [e for e in entries if e.get("id") == finding_id]
    fields = ("check", "region", "resource", "monthly_usd")
    if len(booked) != 1 or any(booked[0].get(field) != orig.get(field) for field in fields):
        fail(f"{orig.get('check')}: expected one matching ledger entry, got {booked}", fixed)

print("E2E PASS (pro 11-30a): fast-snapshot-restore, idle-accelerator, unused-capacity-reservation")
PY
)
