# Sourced by e2e-moto.sh. Check: commitments.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29z.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29z() {
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/$1/history" -usage-days 14 \
      -min-usd 0 -ignore-file none -slack-webhook '' -json > "$dir/$1/$2.json" 2> "$dir/$1/$2.err"
  }

  # commitments runs once on the global pseudo-region with a Team license.
  # It needs Usage, a readable, enrolled Hub, this account's recommendation
  # (or no account on the row), a purchase action and positive AWS savings.
  # The row supplies the finding region and summary (type if blank). Currency
  # and lookback are not gates in LoadCostHub. The check has no tag, age,
  # instance state, attachment, IP count or CloudWatch requirements.
  # Each private Linux Graviton workload is a tagged marker for its own
  # purchase recommendation. Running EC2 with a gp3 root, no nonprod tags,
  # no ASG and busy CPU avoids stopped, idle, Graviton, off-hours and disk
  # findings. CostHubActions excludes purchases and DropCovered only matches
  # cost-hub and compute-optimizer as wrappers, so it never covers purchases.
  mkdir "$dir/commitments"
  vpc=$(p29 ec2 create-vpc --cidr-block 10.102.0.0/16 \
    --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29z-vpc},{Key=e2e-fixture,Value=pro29z}]' \
    --query Vpc.VpcId)
  subnet=$(p29 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.102.1.0/24 --availability-zone "${region}a" \
    --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29z-subnet},{Key=e2e-fixture,Value=pro29z}]' \
    --query Subnet.SubnetId)
  ami=$(p29 ec2 describe-images --owners amazon --query "Images[?Architecture=='arm64' && Platform!='windows'] | [0].ImageId")
  root=$(p29 ec2 describe-images --image-ids "$ami" --query 'Images[0].RootDeviceName')
  describe_pro29z() {
    p29 ec2 describe-instances --instance-ids "$1" --query "Reservations[0].Instances[0].$2"
  }
  launch_pro29z() {
    local instance nic
    instance=$(p29 ec2 run-instances --image-id "$ami" --instance-type "$2" --subnet-id "$subnet" --count 1 \
      --no-associate-public-ip-address \
      --block-device-mappings "DeviceName=$root,Ebs={VolumeType=gp3,VolumeSize=16,Encrypted=true,DeleteOnTermination=true}" \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29z-$1},{Key=e2e-fixture,Value=pro29z}]" \
        "ResourceType=volume,Tags=[{Key=Name,Value=e2e-pro29z-$1-root},{Key=e2e-fixture,Value=pro29z}]" \
      --query 'Instances[0].InstanceId')
    nic=$(describe_pro29z "$instance" 'NetworkInterfaces[0].NetworkInterfaceId')
    p29 ec2 create-tags --resources "$nic" --tags Key=Name,Value="e2e-pro29z-$1-nic" Key=e2e-fixture,Value=pro29z > /dev/null
    p29 ec2 wait instance-running --instance-ids "$instance"
    printf '%s\n' "$instance"
  }
  plant_pro29z_cpu() {
    python3 - "$dir/$1-cpu.json" "$2" <<'PY'
# Neighbor idle-ec2 uses usage.go statMetrics/readMetricWindow and tail.go
# ec2IdleQueries. Its window is [scan time - 14*24h, scan time), period
# 86400, CPUUtilization Average and Maximum, NetworkIn/Out Sum. One busy
# CPU point per daily period is enough. No network series is needed.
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
    p29 cloudwatch put-metric-data --namespace AWS/EC2 --metric-data "file://$dir/$1-cpu.json" > /dev/null
  }

  plan_workload=$(launch_pro29z plan-workload m7g.xlarge)
  ri_workload=$(launch_pro29z ri-workload c6g.large)
  plant_pro29z_cpu plan "$plan_workload"
  plant_pro29z_cpu ri "$ri_workload"
  scan_pro29z commitments before

  p29 ec2 create-tags --resources "$plan_workload" "$ri_workload" --tags Key=costhound-e2e,Value=partial > /dev/null
  plan_tag=$(describe_pro29z "$plan_workload" 'Tags[?Key==`costhound-e2e`].Value | [0]')
  ri_tag=$(describe_pro29z "$ri_workload" 'Tags[?Key==`costhound-e2e`].Value | [0]')
  scan_pro29z commitments partial
  account=$(p29 sts get-caller-identity --query Account)
  partial_ledger="$dir/commitments/history/$account/ledger.json"
  if [[ -f $partial_ledger ]]; then
    cp "$partial_ledger" "$dir/commitments/partial-ledger.json"
  fi

  # Follow each Fix's GetRecommendation first, then apply those terms.
  # The two offering IDs are fixture-only quotes. Moto cannot buy either
  # commitment. The shims retain the purchases for Describe and remove the
  # corresponding Hub rows, while leaving the workloads and Hub enrolled.
  ri_config=$(p29 cost-optimization-hub get-recommendation --recommendation-id e2e-pro29z-ri-purchase \
    --query 'recommendedResourceDetails.ec2ReservedInstances.configuration.[instanceType, numberOfInstancesToPurchase, paymentOption, term]')
  IFS=$'\t' read -r _ ri_count _ <<< "$ri_config"
  ri_id=$(p29 ec2 purchase-reserved-instances-offering --endpoint-url "$AWS_ENDPOINT_URL" \
    --reserved-instances-offering-id e2e-pro29z-ri-offer --instance-count "$ri_count" --query ReservedInstancesId)
  ri_actual=$(p29 ec2 describe-reserved-instances --reserved-instances-ids "$ri_id" \
    --query 'ReservedInstances[0].[ReservedInstancesId, State, InstanceType, InstanceCount, Duration, Tags[?Key==`e2e-fixture`].Value | [0]]')

  plan_config=$(p29 cost-optimization-hub get-recommendation --recommendation-id e2e-pro29z-plan-purchase \
    --query 'recommendedResourceDetails.ec2InstanceSavingsPlans.configuration.[hourlyCommitment, instanceFamily, paymentOption, term]')
  IFS=$'\t' read -r plan_hourly _ <<< "$plan_config"
  plan_id=$(p29 savingsplans create-savings-plan --endpoint-url "$AWS_ENDPOINT_URL" \
    --savings-plan-offering-id e2e-pro29z-plan-offer --commitment "$plan_hourly" \
    --tags '{"Name":"e2e-pro29z-plan","e2e-fixture":"pro29z"}' --query savingsPlanId)
  plan_actual=$(p29 savingsplans describe-savings-plans --savings-plan-ids "$plan_id" \
    --query 'savingsPlans[0].[savingsPlanId, state, ec2InstanceFamily, commitment, termDurationInSeconds, tags."e2e-fixture"]')

  # Cost Explorer stays on, as in 29x. Its utilization and spend reads use
  # 30 full UTC days ending yesterday (exclusive), with no CloudWatch statistic.
  # These new active purchases trigger the reads but have no billed hours in
  # that window, so there is no new commitment-underused or expiring finding.
  scan_pro29z commitments fixed

  python3 - "$dir/commitments" "$region" "$account" "$vpc" "$subnet" "$plan_workload" "$ri_workload" \
    "$plan_tag" "$ri_tag" "$plan_config" "$ri_config" "$plan_id" "$ri_id" "$plan_actual" "$ri_actual" <<'PY'
import json
import math
from pathlib import Path
import sys

(directory, region, account, vpc, subnet, plan_workload, ri_workload, plan_tag, ri_tag,
 plan_config, ri_config, plan_id, ri_id, plan_actual, ri_actual) = sys.argv[1:]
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


before, partial, fixed = (load_json(output / f"{name}.json", {}) for name in ("before", "partial", "fixed"))
required_reads = (
    ("Cost Optimization Hub", "ListRecommendations"), ("EC2", "DescribeInstances"),
    ("CloudWatch", "GetMetricData"), ("EC2", "DescribeReservedInstances"),
    ("savingsplans", "DescribeSavingsPlans"), ("Cost Explorer", "GetCostAndUsage"),
)
purchase_reads = (("Cost Explorer", "GetReservationUtilization"), ("Cost Explorer", "GetSavingsPlansUtilizationDetails"))
skip_ops = {
    "pricing:GetProducts", "cost-optimization-hub:ListRecommendations", "ec2:DescribeReservedInstances",
    "savingsplans:DescribeSavingsPlans", "ce:GetCostAndUsage", "ce:GetReservationUtilization",
    "ce:GetSavingsPlansUtilizationDetails", "cloudwatch:GetMetricData",
}
for run in (before, partial, fixed):
    if (run.get("plan"), run.get("regions"), run.get("account")) != ("team", [region], account):
        fail("unexpected plan, region or account", run)
    skips = [s for s in run.get("skipped") or [] if s.get("what") in skip_ops]
    if skips:
        fail(f"required read was skipped: {skips}", run)
    calls = (run.get("run") or {}).get("calls") or []
    for service, op in required_reads + (purchase_reads if run is fixed else ()):
        reads = [c for c in calls if (c.get("service"), c.get("operation"), c.get("region")) == (service, op, region)]
        if not any(c.get("outcome") == "ok" for c in reads):
            fail(f"expected successful {service} {op} through the read-only guard, got {reads}", run)
    for call in calls:
        if call.get("outcome") == "refused" or not call.get("operation", "").startswith(
            ("Describe", "List", "Get", "Head", "BatchGet", "Lookup", "Search")
        ):
            fail(f"unexpected AWS call from scan: {call}", run)

    # Keep the Hub enrolled, including on the empty fixed read.
    co_skip = {"region": "global", "what": "compute-optimizer:GetEnrollmentStatus",
               "error": "Cost Optimization Hub already includes Compute Optimizer's advice"}
    if co_skip not in (run.get("skipped") or []) or any(f.get("key") == "cost-hub-off" for f in run["findings"]):
        fail("expected an enrolled Hub and the planned Compute Optimizer skip", run)

    priced_total = sum(f["monthly_usd"] for f in run["findings"] if f.get("priced"))
    if not math.isclose(run.get("total_monthly_usd", -1), priced_total, abs_tol=0.001):
        fail(f"expected monthly total of ${priced_total:.2f} from priced findings", run)

if (plan_tag, ri_tag) != ("partial", "partial"):
    fail(f"EC2 retags did not persist: {plan_tag!r}/{ri_tag!r}", partial)
if plan_config.split("\t") != ["0.10", "m7g", "No Upfront", "1"]:
    fail(f"unexpected Savings Plan recommendation terms: {plan_config!r}", fixed)
if ri_config.split("\t") != ["c6g.large", "1", "No Upfront", "1"]:
    fail(f"unexpected RI recommendation terms: {ri_config!r}", fixed)
term = str(365 * 86400)
if plan_actual.split("\t") != ["e2e-pro29z-plan", "active", "m7g", "0.10", term, "pro29z"] or plan_id != "e2e-pro29z-plan":
    fail(f"Savings Plan purchase missing from inventory: {plan_actual!r}", fixed)
if ri_actual.split("\t") != ["e2e-pro29z-ri", "active", "c6g.large", "1", term, "pro29z"] or ri_id != "e2e-pro29z-ri":
    fail(f"RI purchase missing from inventory: {ri_actual!r}", fixed)

# costhub.go:126-132 sets no Priced or MonthlyUSD. The estimate is copied from
# the Hub's estimatedMonthlySavings into Detail, using helpers.go's money.
# Purchase advice uses neither Price List rows nor regional rate defaults.
expected = {
    "e2e-pro29z-plan": ("EC2 Instance Savings Plan", "PurchaseSavingsPlans", 18.40, "e2e-pro29z-plan-purchase"),
    "e2e-pro29z-ri": ("EC2 Reserved Instance", "PurchaseReservedInstances", 21.50, "e2e-pro29z-ri-purchase"),
}
originals = {}
for run in (before, partial):
    ids = {}
    purchase_findings = [f for f in run["findings"] if f.get("check") == "commitments"]
    if len(purchase_findings) != len(expected):
        fail(f"expected {len(expected)} purchase findings, got {purchase_findings}", run)
    for identity, (summary, action, estimate, rec_id) in expected.items():
        rows = [f for f in purchase_findings if f.get("key") == identity]
        if len(rows) != 1:
            fail(f"expected exactly one commitments finding for {identity}, got {rows}", run)
        finding = rows[0]
        if finding.get("priced") is not False or finding.get("monthly_usd") != 0:
            fail(f"{identity}: purchase advice should be unpriced", run)
        if (finding.get("region"), finding.get("resource"), finding.get("confidence")) != (region, f"{identity} {summary}", "medium"):
            fail(f"{identity}: unexpected region, resource or confidence", run)
        detail = f"{action}: AWS estimates ${estimate:.2f} a month saved. Commitments last 1 or 3 years: rightsize first, then buy for what is left"
        if finding.get("detail") != detail or (finding.get("facts") or {}).get("hub_source"):
            fail(f"{identity}: expected own-account advice with detail {detail!r}", run)
        if finding.get("fix") != [
            f"aws cost-optimization-hub get-recommendation --region {region} --recommendation-id {rec_id}",
            "# the exact change, risk and rollback are in the console: Cost Optimization Hub > Recommendations",
        ]:
            fail(f"{identity}: unexpected ordered Fix lines", run)
        ids[identity] = finding.get("id")
    if None in ids.values() or "" in ids.values() or len(set(ids.values())) != len(expected):
        fail(f"expected distinct fixture finding IDs, got {ids}", run)
    if run is before:
        originals = ids
    elif ids != originals:
        fail(f"retagging changed the finding IDs: {originals} -> {ids}", run)

if any(f.get("check") == "commitments" for f in fixed["findings"]):
    fail("purchase advice survived both purchases", fixed)
for run, allowed in ((before, set(originals.values())), (partial, set(originals.values())), (fixed, set())):
    for finding in run["findings"]:
        labels = (finding.get("key", ""), finding.get("resource", ""), *(finding.get("facts") or {}).values())
        if finding.get("id") not in allowed and any(
            "e2e-pro29z-" in label or any(ref in label for ref in (vpc, subnet, plan_workload, ri_workload))
            for label in labels
        ):
            fail(f"unexpected fixture finding {finding.get('check')} on {finding.get('resource')}", run)

# diff_pro.go:46-53 excludes purchase advice from both diff.new and
# diff.resolved, so ledger_pro.go:159-170 never sees a fix to book.
for run, ledger_path in ((partial, output / "partial-ledger.json"),
                         (fixed, output / "history" / account / "ledger.json")):
    diff = run.get("diff")
    if diff is None:
        fail("expected a comparison against the previous scan", run)
    if any(f.get("check") == "commitments" for side in ("new", "resolved") for f in diff.get(side) or []):
        fail("purchase advice entered the diff", run)
    ledger = run.get("ledger") or {}
    if (ledger.get("this_run_fixes"), ledger.get("this_run_monthly_usd")) != (0, 0):
        fail("expected zero booked savings", run)
    if load_json(ledger_path, run):
        fail("expected an empty persisted ledger", run)

print("E2E PASS (pro 11-29z): commitments")
PY
)
