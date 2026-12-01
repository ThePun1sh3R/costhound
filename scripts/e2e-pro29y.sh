# Sourced by e2e-moto.sh. Check: eks-overrequested.
# Fixture: one ACTIVE EKS cluster (k8s 1.34, age back-dated), two Karpenter
# On-Demand t4g.medium nodes (gp3 root, no nonprod tags), Container Insights
# request/use series. Fix lines are comments only (eks_requests.go:92-96);
# the ledger books when running nodes fall (eks_nodegroup_pro.go:104-129).
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29y.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29y() {
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 14 \
      -min-usd 0 -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29y'
  partial_tag=costhound-e2e=partial

  # --- eks-overrequested (eks_requests.go + inventory/eks_fit.go):
  # Silent when: no Usage / no EKSFit; fit periods < 0.9 of window
  # (EKSFitCoverage); cluster Created age < Window; max(mean CPU/mem
  # reserved) < 60 (EKSFullRequests); peak use/request missing or > 0.5;
  # no running EKSNodes; AutoMode/Hybrid/non-ACTIVE skipped by the loader.
  # Medium + priced needs every node karpenter.sh/*, one instance type, and
  # On-Demand EC2Hour prices; NodesNow must match the tagged instance count.
  # Neighbours avoided: gp3 root (no gp2-to-gp3); Graviton t4g.medium +
  # karpenter tags (no ec2-graviton / idle-ec2); no env=dev (no
  # spot-candidate-nonprod); k8s 1.34 (not eks-extended-support); no managed
  # node group (no eks-nodegroup-underused); nodes present (no empty-eks).
  # Reader: periodSeries Average Period 300 over [now-14*24h, now)
  # (eks_fit.go:101, metrics_series_pro.go:28). e2e-moto.sh synthesizes those
  # slots for ClusterName e2e-pro29y-* only (moto would reread ~4k points).
  eks_name=e2e-pro29y-eks
  pool=default
  eks_role=$(p29 iam create-role --role-name e2e-pro29y-eks-role --tags "$tag" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"eks.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
    --query Role.Arn)
  vpc=$(p29 ec2 create-vpc --cidr-block 10.98.0.0/16 \
    --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29y-vpc},{Key=e2e-fixture,Value=pro29y}]' \
    --query Vpc.VpcId)
  sub_a=$(p29 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.98.1.0/24 --availability-zone "${region}a" \
    --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29y-sub-a},{Key=e2e-fixture,Value=pro29y}]' \
    --query Subnet.SubnetId)
  sub_b=$(p29 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.98.2.0/24 --availability-zone "${region}b" \
    --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29y-sub-b},{Key=e2e-fixture,Value=pro29y}]' \
    --query Subnet.SubnetId)
  eks_arn=$(p29 eks create-cluster --name "$eks_name" --role-arn "$eks_role" --kubernetes-version 1.34 \
    --resources-vpc-config "subnetIds=$sub_a,$sub_b" --no-bootstrap-self-managed-addons \
    --tags e2e-fixture=pro29y --query cluster.arn)
  arm_ami=$(p29 ec2 describe-images --owners amazon --filters Name=architecture,Values=arm64 \
    'Name=name,Values=al2023-ami-*' --query "Images[?Platform!='windows'] | [0].ImageId")
  bdm='[{"DeviceName":"/dev/xvda","Ebs":{"VolumeType":"gp3","VolumeSize":20,"DeleteOnTermination":true}}]'
  node_tags="ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29y-node},{Key=e2e-fixture,Value=pro29y},{Key=kubernetes.io/cluster/${eks_name},Value=owned},{Key=karpenter.sh/nodepool,Value=${pool}}]"
  read -r node1 node2 <<< "$(p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.medium --count 2 \
    --subnet-id "$sub_a" --no-associate-public-ip-address --block-device-mappings "$bdm" \
    --tag-specifications "$node_tags" --query 'Instances[].InstanceId')"

  python3 - "$dir" "$eks_name" "$node1" "$node2" <<'PY'
# Seed ListMetrics only: one point per series, ≥2h inside [now-14d, now).
# GetMetricData for these ClusterName values is synthesized in e2e-moto.sh
# (Average, Period 300, full 14d window) so moto does not reread ~4k slots.
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import sys

output, cluster, node1, node2 = sys.argv[1:]
now = datetime.now(timezone.utc)
stamp = now - timedelta(hours=3)
node_metrics = (
    ("node_cpu_reserved_capacity", 80.0, "Percent"),
    ("node_cpu_utilization", 20.0, "Percent"),
    ("node_cpu_limit", 4000.0, "None"),
    ("node_memory_reserved_capacity", 60.0, "Percent"),
    ("node_memory_utilization", 25.0, "Percent"),
    ("node_memory_limit", 16e9, "Bytes"),
)
points = []
for node in (node1, node2):
    dims = [
        {"Name": "ClusterName", "Value": cluster},
        {"Name": "InstanceId", "Value": node},
        {"Name": "NodeName", "Value": f"ip-{node}.ec2.internal"},
    ]
    for metric, value, unit in node_metrics:
        points.append({
            "MetricName": metric, "Value": value, "Unit": unit,
            "Timestamp": stamp.isoformat(), "Dimensions": dims,
        })
points.append({
    "MetricName": "cluster_node_count", "Value": 2.0, "Unit": "Count",
    "Timestamp": stamp.isoformat(),
    "Dimensions": [{"Name": "ClusterName", "Value": cluster}],
})
Path(output, "ci.json").write_text(json.dumps(points))
PY
  p29 cloudwatch put-metric-data --namespace ContainerInsights --metric-data "file://$dir/ci.json" > /dev/null

  scan_pro29y before

  p29 eks tag-resource --resource-arn "$eks_arn" --tags "$partial_tag" > /dev/null
  eks_tag=$(p29 eks list-tags-for-resource --resource-arn "$eks_arn" \
    --query 'tags."costhound-e2e"')
  scan_pro29y partial
  partial_ledger="$dir/history/$(cut -d: -f5 <<< "$eks_arn")/ledger.json"
  if [[ -f $partial_ledger ]]; then
    cp "$partial_ledger" "$dir/partial-ledger.json"
  fi

  # Fix lines are advisory comments (VPA / lower requests). The priced saving
  # books only after Karpenter removes nodes (eks_nodegroup_pro.go:98-129):
  # terminate one node; the GetMetricData shim then serves reserved < 60% so
  # the finding is gone while EKSClusterNodes still lists the cluster.
  p29 ec2 terminate-instances --instance-ids "$node2" > /dev/null
  node2_state=$(p29 ec2 describe-instances --instance-ids "$node2" \
    --query 'Reservations[0].Instances[0].State.Name')
  nodes_left=$(p29 ec2 describe-instances --filters \
    "Name=tag:e2e-fixture,Values=pro29y" "Name=tag:karpenter.sh/nodepool,Values=$pool" \
    "Name=instance-state-name,Values=running" --query 'length(Reservations[].Instances[])')

  scan_pro29y fixed

  python3 - "$dir" "$region" "$eks_name" "$eks_arn" "$node1" "$node2" \
    "$eks_tag" "$node2_state" "$nodes_left" "$vpc" "$sub_a" "$sub_b" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    directory, region, eks_name, eks_arn, node1, node2,
    eks_tag, node2_state, nodes_left, vpc, sub_a, sub_b,
) = sys.argv[1:]
output = Path(directory)
hours = 730
# Same peaks as TestEKSOverRequested "prod": CPU 20/80, memory 25/60.
share = 1 - (25.0 / 60) * 1.25
hour_rate = 0.0336  # AmazonEC2 BoxUsage:t4g.medium in e2e-moto.sh (live 2026-11-29)
fleet = 2 * hour_rate * hours
amount = fleet * share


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
    ("EKS", "ListClusters"),
    ("EC2", "DescribeInstances"),
)
detail_reads = (
    ("EKS", "DescribeCluster"),
    ("EKS", "ListNodegroups"),
    ("EKS", "ListFargateProfiles"),
    ("CloudWatch", "ListMetrics"),
    ("CloudWatch", "GetMetricData"),
    ("Pricing", "GetProducts"),
)
for run in (before, partial, fixed):
    if (run.get("plan") != "team" or run.get("regions") != [region]
            or not run.get("account") or run.get("account") != before.get("account")):
        fail(f"plan/regions/account: {run.get('plan')} {run.get('regions')} {run.get('account')}", run)
    if any(skip.get("what") == "pricing:GetProducts" for skip in (run.get("skipped") or [])):
        fail("Price List read failed", run)
    # Earlier parts leave clusters with missing or short Container Insights history.
    if any(skip.get("what") == "cloudwatch:ContainerInsights"
           and skip.get("resource", "") in ("", eks_name)
           for skip in (run.get("skipped") or [])):
        fail("Container Insights not judged", run)
    calls = (run.get("run") or {}).get("calls") or []
    for service, op in list_reads + (() if run is fixed else detail_reads):
        reads = [c for c in calls if (c.get("service"), c.get("operation"), c.get("region")) == (service, op, region)]
        if not reads and service == "CloudWatch":
            reads = [c for c in calls if c.get("operation") == op]
        if not reads and service == "EKS":
            reads = [c for c in calls if c.get("operation") == op]
        if not any(c.get("outcome") == "ok" for c in reads):
            fail(f"expected successful {service} {op} through the read-only guard, got {reads}", run)
    for call in calls:
        if call.get("outcome") == "refused" or not call.get("operation", "").startswith(
            ("Describe", "List", "Get", "Head", "BatchGet", "Lookup", "Search")
        ):
            fail(f"unexpected AWS call from scan: {call}", run)

if eks_tag != "partial":
    fail(f"partial tag was not applied: {eks_tag!r}", partial)
if node2_state != "terminated" or nodes_left != "1":
    fail(f"fixture fix state: node2={node2_state!r}, running Karpenter nodes={nodes_left!r}", fixed)

check = "eks-overrequested"
facts = {
    "cluster": eks_name, "nodes": "2", "share": f"{share:.4f}",
    "types": "2 t4g.medium", "window_days": "14",
    "cpu_reserved": "80", "mem_reserved": "60",
    "cpu_peak": "25", "mem_peak": "42",
}
orig = one(before, check, eks_name)
again = one(partial, check, eks_name)
for run, finding in ((before, orig), (partial, again)):
    if not finding.get("priced") or not math.isclose(finding.get("monthly_usd", 0), amount, abs_tol=0.01):
        fail(f"{check}: expected ${amount:.2f}/mo, got {finding.get('monthly_usd')}", run)
    if finding.get("resource") != eks_name or finding.get("confidence") != "medium":
        fail(f"{check}: unexpected fixture name or confidence", run)
    if "busiest 5 minutes" not in finding.get("detail", ""):
        fail(f"{check}: unexpected detail", run)
    evidence = finding.get("evidence") or []
    if not any("Container Insights" in entry and "CPU requested" in entry for entry in evidence):
        fail(f"{check}: expected Container Insights evidence", run)
    if not any("node_cpu_utilization" in entry for entry in evidence):
        fail(f"{check}: expected utilization evidence", run)
    # Fix lines are comments only (eks_requests.go:92-96); no AWS CLI fix.
    if not any(entry.startswith("# Find the pods whose requests") for entry in (finding.get("fix") or [])):
        fail(f"{check}: expected VPA fix comment", run)
    for field, value in facts.items():
        if (finding.get("facts") or {}).get(field) != value:
            fail(f"{check}: expected fact {field}={value!r}", run)

finding_id = orig.get("id")
if not finding_id or (again.get("id"), again.get("monthly_usd")) != (finding_id, orig.get("monthly_usd")):
    fail(f"{check}: retagging changed the finding ID or amount", partial)
if matches(fixed, check, eks_name):
    fail(f"{check}: finding survived its fix", fixed)
resolved = (fixed.get("diff") or {}).get("resolved") or []
rows = [f for f in resolved if f.get("id") == finding_id]
if len(rows) != 1 or not math.isclose(rows[0].get("monthly_usd", 0), orig.get("monthly_usd", -1), abs_tol=0.01):
    fail(f"{check}: expected one matching diff.resolved entry, got {rows}", fixed)

for run, expected_ids in ((before, {finding_id}), (partial, {finding_id}), (fixed, set())):
    for finding in run.get("findings") or []:
        labels = (finding.get("key", ""), finding.get("resource", ""), *(finding.get("facts") or {}).values())
        if finding.get("id") not in expected_ids and any(
            "e2e-pro29y-" in label or any(ref in label for ref in (vpc, sub_a, sub_b, eks_name, node1, node2))
            for label in labels
        ):
            fail(f"unexpected fixture finding {finding.get('check')} for {finding.get('resource')}", run)

if (partial.get("ledger") or {}).get("this_run_fixes", 0) != 0:
    fail("partial: retagging must not book savings", partial)
partial_path = output / "partial-ledger.json"
if partial_path.exists() and any(e.get("id") == finding_id for e in (load_json(partial_path, partial) or [])):
    fail("partial: retagged fixture was present in the ledger", partial)
if (fixed.get("ledger") or {}).get("this_run_fixes", 0) != 1:
    fail("fixed: expected 1 priced fix", fixed)

# 2 -> 1 running node books the full priced share (went == priced nodes):
# eks_nodegroup_pro.go:114-129 (share*before ≈ 0.96, before-now = 1).
entries = load_json(output / "history" / before["account"] / "ledger.json", fixed) or []
booked = [e for e in entries if e.get("id") == finding_id]
fields = ("check", "region", "resource", "monthly_usd")
if len(booked) != 1 or any(booked[0].get(field) != orig.get(field) for field in fields):
    fail(f"{check}: expected one matching ledger entry, got {booked}", fixed)

print("E2E PASS (pro 11-29y): eks-overrequested")
PY
)
