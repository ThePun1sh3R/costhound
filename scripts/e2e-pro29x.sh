# Sourced by e2e-moto.sh. Checks: compute-optimizer, cost-hub, commitment-underused.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29x.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29x() {
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/$1/history" -usage-days 14 \
      -min-usd 0 -ignore-file none -slack-webhook '' -json > "$dir/$1/$2.json" 2> "$dir/$1/$2.err"
  }

  # All three checks run on the global pseudo-region. CO only runs while the
  # Hub is off or unread, and enabling the Hub parks earlier CO advice. Run
  # before/partial/fixed independently in the two enrollment modes. Leave
  # Cost Explorer enabled (as in 29u) for the Hub and Savings Plan sequence.
  mkdir "$dir/compute" "$dir/hub"
  vpc=$(p29 ec2 create-vpc --cidr-block 10.94.0.0/16 \
    --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29x-vpc},{Key=e2e-fixture,Value=pro29x}]' \
    --query Vpc.VpcId)
  subnet=$(p29 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.94.1.0/24 --availability-zone "${region}a" \
    --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29x-subnet},{Key=e2e-fixture,Value=pro29x}]' \
    --query Subnet.SubnetId)
  ami=$(p29 ec2 describe-images --owners amazon --query "Images[?Architecture=='arm64' && Platform!='windows'] | [0].ImageId")
  root=$(p29 ec2 describe-images --image-ids "$ami" --query 'Images[0].RootDeviceName')
  launch_pro29x() {
    local instance nic
    instance=$(p29 ec2 run-instances --image-id "$ami" --instance-type "$2" --subnet-id "$subnet" --count 1 \
      --block-device-mappings "DeviceName=$root,Ebs={VolumeType=gp3,VolumeSize=16,Encrypted=true,DeleteOnTermination=true}" \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29x-$1},{Key=e2e-fixture,Value=pro29x}]" \
        "ResourceType=volume,Tags=[{Key=Name,Value=e2e-pro29x-$1-root},{Key=e2e-fixture,Value=pro29x}]" \
      --query 'Instances[0].InstanceId')
    # Moto RunInstances stores instance and volume tags. Tag its NIC directly.
    nic=$(describe_pro29x "$instance" 'NetworkInterfaces[0].NetworkInterfaceId')
    p29 ec2 create-tags --resources "$nic" --tags Key=Name,Value="e2e-pro29x-$1-nic" Key=e2e-fixture,Value=pro29x > /dev/null
    printf '%s\n' "$instance"
  }
  describe_pro29x() {
    p29 ec2 describe-instances --instance-ids "$1" --query "Reservations[0].Instances[0].$2"
  }
  plant_pro29x_cpu() {
    python3 - "$dir/cpu.json" "$1" <<'PY'
# Neighbor idle-ec2 (usage.go -> statMetrics -> readMetricWindow, tail.go ->
# ec2IdleQueries) reads [scan time - 14*24h, scan time), period 86400,
# CPUUtilization Average and Maximum, NetworkIn/Out Sum. One busy CPU point
# per period, four hours behind the clock, with 13 days of reporting. No
# network points are needed. The three target checks don't read CloudWatch.
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import sys

path, instance = sys.argv[1:]
end = datetime.now(timezone.utc) - timedelta(hours=4)
points = [
    {"MetricName": "CPUUtilization", "Value": 25, "Unit": "Percent",
     "Timestamp": (end - timedelta(days=day)).isoformat(),
     "Dimensions": [{"Name": "InstanceId", "Value": instance}]}
    for day in range(13)
]
Path(path).write_text(json.dumps(points))
PY
    p29 cloudwatch put-metric-data --namespace AWS/EC2 --metric-data "file://$dir/cpu.json" > /dev/null
  }
  resize_pro29x() {
    # The CO Fix lines say stop, set the recommended type, then start.
    p29 ec2 stop-instances --instance-ids "$1" > /dev/null
    p29 ec2 wait instance-stopped --instance-ids "$1"
    p29 ec2 modify-instance-attribute --instance-id "$1" --instance-type "{\"Value\":\"$2\"}" > /dev/null
    p29 ec2 start-instances --instance-ids "$1" > /dev/null
    p29 ec2 wait instance-running --instance-ids "$1"
  }
  retag_pro29x() {
    p29 ec2 create-tags --resources "$1" --tags Key=costhound-e2e,Value=partial > /dev/null
    describe_pro29x "$1" 'Tags[?Key==`costhound-e2e`].Value | [0]'
  }

  # --- compute-optimizer: needs Usage, the Hub off/unread, Active enrollment,
  # readable regional recommendations, Overprovisioned EC2, a matching ARN
  # region and a positive finite USD savings estimate. A supplied discounted
  # estimate wins (even if zero), and an already priced idle or ASG rec can
  # take priority. Its reported 14-day lookback is evidence only. No local
  # age, tags, instance state, attachments, IP count or metric gate.
  # Both instances are private, active, current Graviton types, with gp3 root
  # disks, no ASG, no nonprod tags and busy CPU. No stopped-instance, idle-ec2,
  # ec2-graviton, old-instance-type, off-hours or disk findings should appear.
  # A priced removal/rightsizing neighbor can cover the wrapper in DropCovered
  # and park it. Hub-off also emits its own unpriced global enrollment notice.
  co_id=$(launch_pro29x compute t4g.medium)
  plant_pro29x_cpu "$co_id"
  scan_pro29x compute before

  co_tag=$(retag_pro29x "$co_id")
  scan_pro29x compute partial
  account=$(p29 sts get-caller-identity --query Account)
  partial_ledger="$dir/compute/history/$account/ledger.json"
  if [[ -f $partial_ledger ]]; then
    cp "$partial_ledger" "$dir/compute/partial-ledger.json"
  fi

  resize_pro29x "$co_id" t4g.small
  co_state=$(describe_pro29x "$co_id" State.Name)
  co_type=$(describe_pro29x "$co_id" InstanceType)
  scan_pro29x compute fixed

  # --- cost-hub: the tagged hub instance enables the account-wide list fake.
  # Needs Usage, enrollment, a readable list, own-account advice, an action
  # other than a commitment purchase and positive AWS savings. hubFor dedupes
  # by recommendation ID and resource/action. DropCovered matches type,
  # region and ID and parks a Rightsize that a priced native change/removal
  # covers. The instance avoids those overlaps as above. No local age, tags,
  # attachment, status, IP count or metrics gate. Lookback is evidence only.
  # --- commitment-underused: the same marker supplies an active EC2 Instance
  # Savings Plan with a parseable future end, which enables CE's utilization
  # request. The CE row needs an ARN, finite utilization <95% and finite
  # unused commitment worth >=$5/mo after rounding. Inventory joins the ARN
  # to the plan's type, hourly commitment and end date. CE leaves those out
  # except for EndDateTime, used independently to verify the plan is active
  # in the ledger. No local metric, tag, age, attachment or IP count gate.
  # The fixture has no RIs. Empty reservation lists mean no CE RI query.
  # The CE window is 30 full UTC days ending yesterday (exclusive); it has
  # no CloudWatch period or statistic. The plan is older than the return
  # window, far from renewal, and its key has no Cost Optimization Hub type.
  hub_id=$(launch_pro29x hub m7g.xlarge)
  plant_pro29x_cpu "$hub_id"
  scan_pro29x hub before

  hub_tag=$(retag_pro29x "$hub_id")
  scan_pro29x hub partial
  partial_ledger="$dir/hub/history/$account/ledger.json"
  if [[ -f $partial_ledger ]]; then
    cp "$partial_ledger" "$dir/hub/partial-ledger.json"
  fi

  # Follow the Hub Fix's GetRecommendation first, then apply its exact EC2
  # change. Moving this workload onto c7g also makes it eligible for the
  # active c7g Savings Plan in this region, as its Fix directs. Moto models
  # the actual EC2 change. The CE fake makes the new utilization visible
  # immediately so the test doesn't wait for AWS's 30-day bill to roll over.
  hub_target=$(p29 cost-optimization-hub get-recommendation --recommendation-id e2e-pro29x-rightsize \
    --query 'recommendedResourceDetails.ec2Instance.configuration.instance.type')
  resize_pro29x "$hub_id" "$hub_target"
  hub_state=$(describe_pro29x "$hub_id" State.Name)
  hub_type=$(describe_pro29x "$hub_id" InstanceType)
  scan_pro29x hub fixed

  python3 - "$dir" "$region" "$account" "$vpc" "$subnet" "$co_id" "$hub_id" "$co_tag" "$hub_tag" \
    "$co_state" "$co_type" "$hub_state" "$hub_type" <<'PY'
from datetime import datetime, timedelta
import json
import math
from pathlib import Path
import sys

(directory, region, account, vpc, subnet, co_id, hub_id, co_tag, hub_tag,
 co_state, co_type, hub_state, hub_type) = sys.argv[1:]
output = Path(directory)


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


def matches(run, check, identity):
    return [f for f in run.get("findings") or [] if f.get("check") == check and f.get("key") == identity]


def one(run, check, identity):
    got = matches(run, check, identity)
    if len(got) != 1:
        fail(f"expected one {check} for {identity!r}, got {len(got)}", run)
    return got[0]


co_arn, hub_arn = (f"arn:aws:ec2:{region}:{account}:instance/{i}" for i in (co_id, hub_id))
plan_id = "e2e-pro29x-plan"
plan_arn = f"arn:aws:savingsplans::{account}:savingsplan/{plan_id}"
compute_reads = (
    ("Compute Optimizer", "GetEnrollmentStatus"), ("Compute Optimizer", "GetIdleRecommendations"),
    ("Compute Optimizer", "GetAutoScalingGroupRecommendations"), ("Compute Optimizer", "GetEC2InstanceRecommendations"),
    ("Compute Optimizer", "GetEBSVolumeRecommendations"), ("Compute Optimizer", "GetLambdaFunctionRecommendations"),
    ("Compute Optimizer", "GetRDSDatabaseRecommendations"), ("Compute Optimizer", "GetECSServiceRecommendations"),
)
base_reads = (("EC2", "DescribeInstances"), ("CloudWatch", "GetMetricData"),
              ("savingsplans", "DescribeSavingsPlans"), ("Cost Explorer", "GetCostAndUsage"))
hub_reads = (("Cost Optimization Hub", "ListRecommendations"), ("Cost Explorer", "GetSavingsPlansUtilizationDetails"))
skip_ops = {"pricing:GetProducts", "cost-optimization-hub:ListRecommendations", "savingsplans:DescribeSavingsPlans",
            "ce:GetReservationUtilization", "ce:GetSavingsPlansUtilizationDetails",
            *(f"compute-optimizer:{op}" for _, op in compute_reads), "compute-optimizer:SavingsOpportunity"}

# Compute Optimizer picks the fake's 10.25 discounted USD rather than its
# 12.26 On-Demand estimate. Hub uses estimatedMonthlySavings directly.
# CE bills $0.05/h × 720 unused hours, normalized to a 730-hour month.
priced = {
    "compute": {"compute-optimizer": (
        "Ec2Instance|" + co_arn, co_id, region, 10.25, "medium",
        {"arn": co_arn, "account": account, "resource_type": "Ec2Instance", "finding": "Overprovisioned"},
        ("t4g.medium → t4g.small", "based on 14 days of use", "estimate after discounts"),
        (f"# stop, change type, then start: aws ec2 stop-instances --region {region} --instance-ids {co_id}",
         f'# aws ec2 modify-instance-attribute --region {region} --instance-id {co_id} --instance-type \'{{"Value": "t4g.small"}}\'',
         f"# aws ec2 start-instances --region {region} --instance-ids {co_id}"),
    )},
    "hub": {
        "cost-hub": (
            hub_arn, hub_arn, region, 55.25, "medium",
            {"arn": hub_arn, "account": account, "resource_type": "Ec2Instance", "action": "Rightsize"},
            ("m7g.xlarge → c7g.large", "based on 14 days of use", "AWS estimate from ComputeOptimizer"),
            ("aws cost-optimization-hub get-recommendation --region us-east-1 --recommendation-id e2e-pro29x-rightsize",),
        ),
        "commitment-underused": (
            plan_arn, plan_id, "global", round(0.05 * 720 * 730 / 720, 2), "high",
            {"arn": plan_arn, "service": "Savings Plan", "kind": "savings-plan", "utilization_pct": "0.0",
             "unused_usd_30d": "36.00", "size": "3600", "target_size": "0"},
            ("EC2Instance Savings Plan ($0.05 an hour)", "used 0.0% of its commitment over 30 days"),
            ("# move eligible usage onto it (same region and instance family for EC2 Instance Savings Plans)",),
        ),
    },
}

for mode, expected in priced.items():
    lane = output / mode
    before, partial, fixed = (load_json(lane / f"{name}.json", {}) for name in ("before", "partial", "fixed"))
    for run in (before, partial, fixed):
        if (run.get("plan"), run.get("regions"), run.get("account")) != ("team", [region], account):
            fail(f"{mode}: unexpected plan, region or account", run)
        skips = [s for s in run.get("skipped") or [] if s.get("what") in skip_ops]
        if mode == "hub":
            wanted = {"region": "global", "what": "compute-optimizer:GetEnrollmentStatus",
                      "error": "Cost Optimization Hub already includes Compute Optimizer's advice"}
            if skips != [wanted]:
                fail(f"{mode}: expected only the planned CO skip, got {skips}", run)
        elif skips:
            fail(f"{mode}: required read was skipped: {skips}", run)

        calls = (run.get("run") or {}).get("calls") or []
        for service, op in base_reads + (hub_reads if mode == "hub" else compute_reads):
            reads = [c for c in calls if (c.get("service"), c.get("operation"), c.get("region")) == (service, op, region)]
            if not any(c.get("outcome") == "ok" for c in reads):
                fail(f"{mode}: expected successful {service} {op} through the read-only guard, got {reads}", run)
        for call in calls:
            if call.get("outcome") == "refused" or not call.get("operation", "").startswith(
                ("Describe", "List", "Get", "Head", "BatchGet", "Lookup", "Search")
            ):
                fail(f"{mode}: unexpected AWS call from scan: {call}", run)

        if mode == "compute":
            notice = one(run, "cost-hub", "cost-hub-off")
            # costhub.go:46-54 deliberately emits an unpriced opt-in notice.
            if notice.get("priced") or notice.get("monthly_usd") != 0 or notice.get("region") != "global":
                fail("Hub enrollment notice should be unpriced and global", run)
        elif matches(run, "cost-hub", "cost-hub-off") or (run.get("active_commitments") or {}).get(plan_arn) != "active":
            fail("expected Hub enrollment and an active Cost Explorer Savings Plan row", run)

    tag, state, shape = (co_tag, co_state, co_type) if mode == "compute" else (hub_tag, hub_state, hub_type)
    if tag != "partial":
        fail(f"{mode}: EC2 retag did not persist: {tag!r}", partial)
    if (state, shape) != ("running", "t4g.small" if mode == "compute" else "c7g.large"):
        fail(f"{mode}: instance fix state/type {state!r}/{shape!r}", fixed)

    originals = {}
    resolved = (fixed.get("diff") or {}).get("resolved") or []
    for check, (identity, resource, location, amount, confidence, facts, details, fixes) in expected.items():
        orig = one(before, check, identity)
        again = one(partial, check, identity)
        for run, finding in ((before, orig), (partial, again)):
            if not finding.get("priced") or not math.isclose(finding.get("monthly_usd", 0), amount, abs_tol=0.001):
                fail(f"{check}: expected ${amount:.2f}/mo, got {finding.get('monthly_usd')}", run)
            if (finding.get("region"), finding.get("resource"), finding.get("confidence")) != (location, resource, confidence):
                fail(f"{check}: unexpected region, resource or confidence", run)
            if any(detail not in finding.get("detail", "") for detail in details):
                fail(f"{check}: expected detail fragments {details}", run)
            fix = finding.get("fix") or []
            if not all(line in fix for line in fixes) or [fix.index(line) for line in fixes] != sorted(fix.index(line) for line in fixes):
                fail(f"{check}: expected ordered Fix lines {fixes}", run)
            actual_facts = finding.get("facts") or {}
            if any(actual_facts.get(name) != value for name, value in facts.items()):
                fail(f"{check}: expected facts {facts}", run)
            if check == "commitment-underused":
                try:
                    scanned = datetime.fromisoformat(run.get("scanned_at", "").replace("Z", "+00:00"))
                except ValueError:
                    fail(f"{check}: expected a valid scan timestamp", run)
                end = scanned.date() - timedelta(days=1)
                start = end - timedelta(days=30)
                if (actual_facts.get("window_start"), actual_facts.get("window_end")) != (start.isoformat(), end.isoformat()):
                    fail(f"{check}: expected [{start}, {end}) UTC Cost Explorer window", run)
                try:
                    end_date = datetime.fromisoformat(actual_facts.get("end_date", "")).date()
                except ValueError:
                    fail(f"{check}: expected a valid plan end date", run)
                if end_date <= end + timedelta(days=60):
                    fail(f"{check}: fixture plan expires within the renewal window", run)
        finding_id = orig.get("id")
        if not finding_id or (again.get("id"), again.get("monthly_usd")) != (finding_id, orig.get("monthly_usd")):
            fail(f"{check}: retagging changed the finding ID or amount", partial)
        originals[finding_id] = orig
        if matches(fixed, check, identity):
            fail(f"{check}: finding survived its fix", fixed)
        rows = [f for f in resolved if f.get("id") == finding_id]
        if len(rows) != 1 or rows[0].get("monthly_usd") != orig.get("monthly_usd"):
            fail(f"{check}: expected one matching diff.resolved entry, got {rows}", fixed)

    if len(originals) != len(expected):
        fail(f"{mode}: fixture finding IDs must be distinct", before)
    for run, allowed in ((before, originals), (partial, originals), (fixed, {})):
        for finding in run.get("findings") or []:
            labels = (finding.get("key", ""), finding.get("resource", ""), *(finding.get("facts") or {}).values())
            if finding.get("id") not in allowed and any(
                "e2e-pro29x-" in label or any(ref in label for ref in (vpc, subnet, co_id, hub_id)) for label in labels
            ):
                fail(f"{mode}: unexpected fixture finding {finding.get('check')} on {finding.get('resource')}", run)

    if (partial.get("ledger") or {}).get("this_run_fixes", 0) != 0:
        fail(f"{mode}: partial retag booked savings", partial)
    if any(f.get("id") in originals for f in (partial.get("diff") or {}).get("resolved", [])):
        fail(f"{mode}: partial retag resolved a finding", partial)
    partial_path = lane / "partial-ledger.json"
    if partial_path.exists() and any(e.get("id") in originals for e in (load_json(partial_path, partial) or [])):
        fail(f"{mode}: partial fixture was present in the ledger", partial)
    if (fixed.get("ledger") or {}).get("this_run_fixes", 0) != len(expected):
        fail(f"{mode}: expected {len(expected)} priced fixes", fixed)

    # diff_pro.go:214-226 requires readable sources and delegates the plan to
    # commitment_underused_pro.go:16-30, which books the full prior amount
    # only with an active CE row still present when the waste disappears.
    # ledger_pro.go:168-208 books the priced findings by stable ID once.
    entries = load_json(lane / "history" / account / "ledger.json", fixed) or []
    for finding_id, orig in originals.items():
        booked = [e for e in entries if e.get("id") == finding_id]
        if len(booked) != 1 or any(booked[0].get(field) != orig.get(field) for field in ("check", "region", "resource", "monthly_usd")):
            fail(f"{orig.get('check')}: expected one matching ledger entry, got {booked}", fixed)

print("E2E PASS (pro 11-29x): compute-optimizer, cost-hub, commitment-underused")
PY
)
