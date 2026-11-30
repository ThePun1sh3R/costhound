# Sourced by e2e-moto.sh after the other paid parts. Uses its moto server,
# Team license (KEY), binary (BIN) and AWS CLI helper (q).
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  # s3-cold-standard-bucket needs both s3:ListBucketMetricsConfigurations
  # and s3:ListBucketIntelligentTieringConfigurations to judge the bucket.
  # Moto 5.2.5 implements neither S3 API.
  vpc=$(p29 ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId')
  sub_a=$(p29 ec2 describe-subnets --filters Name=vpc-id,Values="$vpc" Name=availability-zone,Values="${region}a" --query 'Subnets[0].SubnetId')
  sub_b=$(p29 ec2 describe-subnets --filters Name=vpc-id,Values="$vpc" Name=availability-zone,Values="${region}b" --query 'Subnets[0].SubnetId')
  x86_ami=$(p29 ec2 describe-images --owners amazon --filters Name=architecture,Values=x86_64 'Name=name,Values=al2022-ami-*' --query 'Images[0].ImageId')
  arm_ami=$(p29 ec2 describe-images --owners amazon --filters Name=architecture,Values=arm64 'Name=name,Values=al2022-ami-*' --query 'Images[0].ImageId')

  karp_cluster=e2e-pro29-karpenter
  karp_pool=batch
  eks_cluster=e2e-pro29-eks
  nodegroup=workers
  asg=e2e-pro29-asg
  role=arn:aws:iam::123456789012:role/e2e-eks
  for cluster in "$karp_cluster" "$eks_cluster"; do
    p29 eks create-cluster --name "$cluster" --role-arn "$role" --tags env=dev \
      --resources-vpc-config subnetIds="$sub_a","$sub_b" > /dev/null
  done

  launch_karpenter() {
    p29 ec2 run-instances --image-id "$x86_ami" --instance-type m5.large --count "$1" --subnet-id "$sub_a" \
      --no-associate-public-ip-address --tag-specifications \
      "ResourceType=instance,Tags=[{Key=eks:eks-cluster-name,Value=$karp_cluster},{Key=karpenter.sh/nodepool,Value=$karp_pool},{Key=env,Value=dev},{Key=e2e-fixture,Value=pro29}]" \
      --query 'Instances[].InstanceId' "${@:2}"
  }
  read -r karp1 karp2 <<< "$(launch_karpenter 2)"

  # Use Graviton for the groups so a Spot or Graviton recommendation on the
  # same members cannot change the estimate being tested.
  p29 ec2 create-launch-template --launch-template-name "$asg" \
    --launch-template-data "{\"ImageId\":\"$arm_ami\",\"InstanceType\":\"t4g.medium\"}" > /dev/null
  p29 autoscaling create-auto-scaling-group --auto-scaling-group-name "$asg" --launch-template LaunchTemplateName="$asg" \
    --min-size 1 --max-size 2 --desired-capacity 1 --vpc-zone-identifier "$sub_a" \
    --tags Key=env,Value=dev,PropagateAtLaunch=true Key=e2e-fixture,Value=pro29,PropagateAtLaunch=true
  asg_member=$(p29 autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$asg" --query 'AutoScalingGroups[0].Instances[0].InstanceId')

  ng_arn=$(p29 eks create-nodegroup --cluster-name "$eks_cluster" --nodegroup-name "$nodegroup" --node-role "$role" \
    --subnets "$sub_a" --instance-types t4g.medium --ami-type AL2023_ARM_64_STANDARD --capacity-type ON_DEMAND \
    --scaling-config minSize=2,maxSize=3,desiredSize=2 --query nodegroup.nodegroupArn)
  # Moto stores the EKS config but doesn't launch EC2 workers for it.
  read -r eks1 eks2 <<< "$(p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.medium --count 2 --subnet-id "$sub_a" \
    --no-associate-public-ip-address --tag-specifications \
    "ResourceType=instance,Tags=[{Key=eks:cluster-name,Value=$eks_cluster},{Key=eks:nodegroup-name,Value=$nodegroup},{Key=e2e-fixture,Value=pro29}]" \
    --query 'Instances[].InstanceId')"

  # Two public NATs with one private route table and a workload in each AZ.
  priv_a=$(p29 ec2 create-subnet --vpc-id "$vpc" --cidr-block 172.31.240.0/24 --availability-zone "${region}a" --query Subnet.SubnetId)
  priv_b=$(p29 ec2 create-subnet --vpc-id "$vpc" --cidr-block 172.31.241.0/24 --availability-zone "${region}b" --query Subnet.SubnetId)
  eip_a=$(p29 ec2 allocate-address --domain vpc --query AllocationId)
  eip_b=$(p29 ec2 allocate-address --domain vpc --query AllocationId)
  nat_tags='ResourceType=natgateway,Tags=[{Key=env,Value=dev},{Key=e2e-fixture,Value=pro29}]'
  nat_a=$(p29 ec2 create-nat-gateway --subnet-id "$sub_a" --allocation-id "$eip_a" --tag-specifications "$nat_tags" --query NatGateway.NatGatewayId)
  nat_b=$(p29 ec2 create-nat-gateway --subnet-id "$sub_b" --allocation-id "$eip_b" --tag-specifications "$nat_tags" --query NatGateway.NatGatewayId)
  rt_a=$(p29 ec2 create-route-table --vpc-id "$vpc" --query RouteTable.RouteTableId)
  rt_b=$(p29 ec2 create-route-table --vpc-id "$vpc" --query RouteTable.RouteTableId)
  p29 ec2 create-route --route-table-id "$rt_a" --destination-cidr-block 0.0.0.0/0 --nat-gateway-id "$nat_a" > /dev/null
  p29 ec2 create-route --route-table-id "$rt_b" --destination-cidr-block 0.0.0.0/0 --nat-gateway-id "$nat_b" > /dev/null
  p29 ec2 associate-route-table --route-table-id "$rt_a" --subnet-id "$priv_a" > /dev/null
  p29 ec2 associate-route-table --route-table-id "$rt_b" --subnet-id "$priv_b" > /dev/null
  for subnet in "$priv_a" "$priv_b"; do
    p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.medium --count 1 --subnet-id "$subnet" \
      --no-associate-public-ip-address > /dev/null
  done

  python3 - "$dir" "$asg" "$eks_cluster" "$eks1" "$eks2" "$nat_a" "$nat_b" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

output, asg, cluster, eks1, eks2, nat_a, nat_b = sys.argv[1:]
now = datetime.now(timezone.utc)

def point(metric, value, at, **dims):
    return {"MetricName": metric, "Value": value, "Timestamp": at.isoformat(),
            "Dimensions": [{"Name": name, "Value": value} for name, value in dims.items()]}

def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i:i + 250]))

# Include an extra day so a scan crossing an hour boundary still sees four weeks.
hour = now.replace(minute=0, second=0, microsecond=0)
points = []
for i in range(29 * 24 + 1):
    at = hour - timedelta(hours=i)
    points.append(point("CPUUtilization", 2 if at.hour < 8 else 40, at, AutoScalingGroupName=asg))
write_batches("asg", points)

# One day of five-minute samples. Two identical nodes each request 20% of
# their capacity and use 10%, so the measured workload fits on one node.
start = hour - timedelta(days=1)
points = []
for i in range(300):
    at = start + timedelta(minutes=5*i)
    points.append(point("cluster_node_count", 2, at, ClusterName=cluster))
    for node in (eks1, eks2):
        for metric, value in zip(("node_cpu_reserved_capacity", "node_cpu_utilization", "node_cpu_limit",
                                  "node_memory_reserved_capacity", "node_memory_utilization", "node_memory_limit"),
                                 (20, 10, 2000, 20, 10, 4 * 1024**3)):
            points.append(point(metric, value, at, ClusterName=cluster, InstanceId=node, NodeName=f"node-{node}"))
write_batches("eks", points)

# Each day has both directions. The quiet NAT processes 4 GB per day, above
# idle-nat's 1 GiB threshold but cheap enough to send across zones.
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
write_batches("nat", [point(metric, value, midnight - timedelta(days=d) + timedelta(minutes=5), NatGatewayId=nat)
                      for d in (1, 2) for nat, value in ((nat_a, 5e9), (nat_b, 2e9))
                      for metric in ("BytesOutToDestination", "BytesInFromDestination")])
# idle-nat reads the last 24 hours, not whole days: a point from today keeps
# both NATs out of it without changing the whole days nat-share-nonprod reads.
write_batches("nat-today", [point("BytesOutToDestination", 2e9, max(midnight, now - timedelta(seconds=30)), NatGatewayId=nat)
                            for nat in (nat_a, nat_b)])
PY
  for fixture in asg eks nat; do
    case "$fixture" in
      asg) namespace=AWS/EC2 ;;
      eks) namespace=ContainerInsights ;;
      nat) namespace=AWS/NATGateway ;;
    esac
    for batch in "$dir/$fixture-"*.json; do
      p29 cloudwatch put-metric-data --namespace "$namespace" --metric-data "file://$batch"
    done
  done

  scan_pro29 before

  # One Spot instance during a rolling conversion and routes moved off a
  # NAT that still bills must leave both original estimates pending.
  launch_karpenter 1 --instance-market-options MarketType=spot > /dev/null
  p29 ec2 replace-route --route-table-id "$rt_b" --destination-cidr-block 0.0.0.0/0 --nat-gateway-id "$nat_a" > /dev/null
  scan_pro29 partial

  launch_karpenter 1 --instance-market-options MarketType=spot > /dev/null
  p29 ec2 terminate-instances --instance-ids "$karp1" "$karp2" > /dev/null
  p29 autoscaling put-scheduled-update-group-action --auto-scaling-group-name "$asg" --scheduled-action-name costhound-off-00 \
    --recurrence '0 0 * * *' --time-zone Etc/UTC --min-size 0 --max-size 2 --desired-capacity 0
  p29 autoscaling put-scheduled-update-group-action --auto-scaling-group-name "$asg" --scheduled-action-name costhound-on-07 \
    --recurrence '0 7 * * *' --time-zone Etc/UTC --min-size 1 --max-size 2 --desired-capacity 1
  p29 eks update-nodegroup-config --cluster-name "$eks_cluster" --nodegroup-name "$nodegroup" \
    --scaling-config minSize=1,maxSize=3,desiredSize=1 > /dev/null
  p29 ec2 terminate-instances --instance-ids "$eks2" > /dev/null
  p29 ec2 delete-nat-gateway --nat-gateway-id "$nat_b" > /dev/null
  # In moto the deleted NAT leaves the EIP associated with its interface.
  assoc=$(p29 ec2 describe-addresses --allocation-ids "$eip_b" --query 'Addresses[0].AssociationId')
  if [ -n "$assoc" ] && [ "$assoc" != None ]; then
    p29 ec2 disassociate-address --association-id "$assoc"
  fi
  p29 ec2 release-address --allocation-id "$eip_b"
  scan_pro29 fixed

  python3 - "$dir" "$region" "$karp_cluster" "$karp_pool" "$karp1" "$karp2" "$asg" "$asg_member" \
    "$ng_arn" "$eks_cluster" "$nodegroup" "$nat_a" "$nat_b" "$eip_b" "$vpc" <<'PY'
import json
import math
from pathlib import Path
import sys

(output, region, karp_cluster, pool, karp1, karp2, asg, asg_member, ng_arn, eks_cluster,
 nodegroup, nat_a, nat_b, eip_b, vpc) = sys.argv[1:]
output = Path(output)
before, partial, fixed = (json.loads((output / f"{stage}.json").read_text()) for stage in ("before", "partial", "fixed"))
for run in (before, partial, fixed):
    assert run["plan"] == "team" and run["regions"] == [region], (run["plan"], run["regions"])

spot = "spot-candidate-nonprod"
off = "off-hours"
eks = "eks-nodegroup-underused"
nat = "nat-share-nonprod"
expected = {
    spot: (f"karpenter/{karp_cluster}/{pool}", 2 * (0.096 - 0.00001) * 730,
           {"kind": "karpenter", "cluster": karp_cluster, "group": pool, "instance_count": "2",
            "instance_types": "m5.large", "nonprod_tags": "env=dev", "on_demand_monthly": "140.16", "spot_monthly": "0.01"}),
    off: (f"asg/{asg}", 0.0336 * 730 * 42 / 168,
          {"kind": "asg", "group": asg, "instance_type": "t4g.medium", "desired": "1", "saved_hours": "42",
           "weeks": "4", "nonprod_tags": "env=dev"}),
    eks: (ng_arn, 0.0336 * 730,
          {"cluster": eks_cluster, "nodegroup": nodegroup, "arn": ng_arn, "nodes_now": "2", "nodes_needed": "1",
           "min_size": "2", "desired_size": "2", "zones": region + "a"}),
    nat: (nat_b, 0.045 * 730 + 0.005 * 730 - 4 * 30.4 * 2 * 0.01,
          {"nat": nat_b, "allocation_id": eip_b, "shared_nat": nat_a, "vpc": vpc,
           "zone": region + "b", "shared_zone": region + "a", "labels": "env=dev"}),
}

def matches(report, check, key):
    return [f for f in report.get("findings", []) if f["check"] == check and f.get("key", f["resource"]) == key]

original = {}
for check, (key, amount, facts) in expected.items():
    findings = matches(before, check, key)
    assert len(findings) == 1, (check, key, findings, before.get("skipped"))
    f = original[check] = findings[0]
    assert f["priced"] is True and math.isclose(f["monthly_usd"], amount, abs_tol=0.005), (check, amount, f)
    assert {k: f["facts"].get(k) for k in facts} == facts, (check, facts, f["facts"])
    assert not matches(fixed, check, key), (check, matches(fixed, check, key))
assert original[spot]["facts"]["sample"] in (karp1, karp2)
assert original[off]["facts"].get("arn", "").endswith(f"autoScalingGroupName/{asg}"), original[off]
assert asg_member != "None", asg_member

for check, pending in ((spot, "pending_spot_conversions"), (nat, "pending_nat_shares")):
    f = original[check]
    assert not matches(partial, check, expected[check][0]), (check, partial.get("findings"))
    assert any(p["id"] == f["id"] for p in partial.get(pending, [])), (check, partial.get(pending))
assert partial["ledger"]["this_run_fixes"] == 0, partial["ledger"]

entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
resolved = [e for e in entries if e["check"] in expected]
assert len(resolved) == len(expected) and {e["check"] for e in resolved} == expected.keys(), resolved
for e in resolved:
    f = original[e["check"]]
    assert (e["id"], e["resource"], e["monthly_usd"]) == (f["id"], f["resource"], f["monthly_usd"]), (e, f)
    assert "back_at" not in e and any(d["id"] == e["id"] for d in fixed["diff"]["resolved"]), e

print("E2E PASS (pro 11-29): spot-candidate-nonprod (karpenter), off-hours (asg), eks-nodegroup-underused, nat-share-nonprod")
PY
)
