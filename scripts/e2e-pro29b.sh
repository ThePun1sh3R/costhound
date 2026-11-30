# Sourced by e2e-moto.sh after e2e-pro29.sh. Pro checks: flow-logs-duplicate,
# endpoint-extra-zones, tgw-vpc-peering, nlb-cross-zone.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29b.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29b() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  arm_ami=$(p29 ec2 describe-images --owners amazon --filters Name=architecture,Values=arm64 'Name=name,Values=al2022-ami-*' --query 'Images[0].ImageId')
  flow_role=arn:aws:iam::123456789012:role/e2e-pro29b-flow
  p29 iam create-role --role-name e2e-pro29b-flow --assume-role-policy-document \
    '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"vpc-flow-logs.amazonaws.com"},"Action":"sts:AssumeRole"}]}' > /dev/null 2>&1 || true
  p29 iam put-role-policy --role-name e2e-pro29b-flow --policy-name flow --policy-document \
    '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["logs:CreateLogStream","logs:PutLogEvents","logs:DescribeLogGroups","logs:DescribeLogStreams"],"Resource":"*"}]}' > /dev/null 2>&1 || true

  # --- flow-logs-duplicate: VPC ALL covers a subnet ACCEPT flow log ---
  fl_vpc=$(p29 ec2 create-vpc --cidr-block 10.31.0.0/16 --query Vpc.VpcId)
  p29 ec2 create-tags --resources "$fl_vpc" --tags Key=e2e-fixture,Value=pro29b > /dev/null
  fl_sub=$(p29 ec2 create-subnet --vpc-id "$fl_vpc" --cidr-block 10.31.3.0/24 --availability-zone "${region}a" --query Subnet.SubnetId)
  p29 ec2 create-tags --resources "$fl_sub" --tags Key=e2e-fixture,Value=pro29b > /dev/null
  p29 logs create-log-group --log-group-name /e2e/pro29b/flow-cover > /dev/null
  p29 logs create-log-group --log-group-name /e2e/pro29b/flow-dup > /dev/null
  p29 ec2 create-flow-logs --resource-type VPC --resource-ids "$fl_vpc" --traffic-type ALL --max-aggregation-interval 600 \
    --log-destination-type cloud-watch-logs --log-group-name /e2e/pro29b/flow-cover --deliver-logs-permission-arn "$flow_role" \
    --tag-specifications "ResourceType=flow-log,Tags=[{Key=e2e-fixture,Value=pro29b}]" > /dev/null
  dup_fl=$(p29 ec2 create-flow-logs --resource-type Subnet --resource-ids "$fl_sub" --traffic-type ACCEPT --max-aggregation-interval 600 \
    --log-destination-type cloud-watch-logs --log-group-name /e2e/pro29b/flow-dup --deliver-logs-permission-arn "$flow_role" \
    --tag-specifications "ResourceType=flow-log,Tags=[{Key=e2e-fixture,Value=pro29b}]" --query FlowLogIds[0])
  p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.micro --count 1 --subnet-id "$fl_sub" \
    --no-associate-public-ip-address --tag-specifications "ResourceType=instance,Tags=[{Key=e2e-fixture,Value=pro29b}]" > /dev/null

  # --- endpoint-extra-zones: SSM interface endpoint in a,b,c; workloads only in a ---
  ep_vpc=$(p29 ec2 create-vpc --cidr-block 10.32.0.0/16 --query Vpc.VpcId)
  p29 ec2 create-tags --resources "$ep_vpc" --tags Key=e2e-fixture,Value=pro29b > /dev/null
  ep_sub_a=$(p29 ec2 create-subnet --vpc-id "$ep_vpc" --cidr-block 10.32.10.0/25 --availability-zone "${region}a" --query Subnet.SubnetId)
  ep_sub_b=$(p29 ec2 create-subnet --vpc-id "$ep_vpc" --cidr-block 10.32.10.128/25 --availability-zone "${region}b" --query Subnet.SubnetId)
  ep_sub_c=$(p29 ec2 create-subnet --vpc-id "$ep_vpc" --cidr-block 10.32.11.0/25 --availability-zone "${region}c" --query Subnet.SubnetId)
  for s in "$ep_sub_a" "$ep_sub_b" "$ep_sub_c"; do
    p29 ec2 create-tags --resources "$s" --tags Key=e2e-fixture,Value=pro29b > /dev/null
  done
  ep_sg=$(p29 ec2 create-security-group --group-name e2e-pro29b-ep --description e2e --vpc-id "$ep_vpc" --query GroupId)
  p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.micro --count 2 --subnet-id "$ep_sub_a" \
    --security-group-ids "$ep_sg" --no-associate-public-ip-address \
    --tag-specifications "ResourceType=instance,Tags=[{Key=e2e-fixture,Value=pro29b}]" > /dev/null
  vpce=$(p29 ec2 create-vpc-endpoint --vpc-id "$ep_vpc" --vpc-endpoint-type Interface \
    --service-name "com.amazonaws.${region}.ssm" --subnet-ids "$ep_sub_a" "$ep_sub_b" "$ep_sub_c" \
    --tag-specifications "ResourceType=vpc-endpoint,Tags=[{Key=e2e-fixture,Value=pro29b}]" --query VpcEndpoint.VpcEndpointId)

  # --- tgw-vpc-peering: two VPCs, one owned TGW, routes inside each other's CIDRs ---
  vpc_a=$(p29 ec2 create-vpc --cidr-block 10.33.0.0/16 --query Vpc.VpcId)
  vpc_b=$(p29 ec2 create-vpc --cidr-block 10.34.0.0/16 --query Vpc.VpcId)
  for v in "$vpc_a" "$vpc_b"; do
    p29 ec2 create-tags --resources "$v" --tags Key=e2e-fixture,Value=pro29b > /dev/null
  done
  tgw_a_sub=$(p29 ec2 create-subnet --vpc-id "$vpc_a" --cidr-block 10.33.1.0/24 --availability-zone "${region}a" --query Subnet.SubnetId)
  tgw_b_sub=$(p29 ec2 create-subnet --vpc-id "$vpc_b" --cidr-block 10.34.2.0/24 --availability-zone "${region}b" --query Subnet.SubnetId)
  tgw=$(p29 ec2 create-transit-gateway --query TransitGateway.TransitGatewayId)
  p29 ec2 create-tags --resources "$tgw" --tags Key=e2e-fixture,Value=pro29b > /dev/null
  att_a=$(p29 ec2 create-transit-gateway-vpc-attachment --transit-gateway-id "$tgw" --vpc-id "$vpc_a" --subnet-ids "$tgw_a_sub" \
    --tag-specifications "ResourceType=transit-gateway-attachment,Tags=[{Key=e2e-fixture,Value=pro29b}]" \
    --query TransitGatewayVpcAttachment.TransitGatewayAttachmentId)
  att_b=$(p29 ec2 create-transit-gateway-vpc-attachment --transit-gateway-id "$tgw" --vpc-id "$vpc_b" --subnet-ids "$tgw_b_sub" \
    --tag-specifications "ResourceType=transit-gateway-attachment,Tags=[{Key=e2e-fixture,Value=pro29b}]" \
    --query TransitGatewayVpcAttachment.TransitGatewayAttachmentId)
  rt_a=$(p29 ec2 create-route-table --vpc-id "$vpc_a" --query RouteTable.RouteTableId)
  rt_b=$(p29 ec2 create-route-table --vpc-id "$vpc_b" --query RouteTable.RouteTableId)
  p29 ec2 create-route --route-table-id "$rt_a" --destination-cidr-block 10.34.0.0/16 --transit-gateway-id "$tgw" > /dev/null
  p29 ec2 create-route --route-table-id "$rt_b" --destination-cidr-block 10.33.0.0/16 --transit-gateway-id "$tgw" > /dev/null
  p29 ec2 associate-route-table --route-table-id "$rt_a" --subnet-id "$tgw_a_sub" > /dev/null
  p29 ec2 associate-route-table --route-table-id "$rt_b" --subnet-id "$tgw_b_sub" > /dev/null
  p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.micro --count 1 --subnet-id "$tgw_a_sub" \
    --no-associate-public-ip-address --tag-specifications "ResourceType=instance,Tags=[{Key=e2e-fixture,Value=pro29b}]" > /dev/null
  p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.micro --count 1 --subnet-id "$tgw_b_sub" \
    --no-associate-public-ip-address --tag-specifications "ResourceType=instance,Tags=[{Key=e2e-fixture,Value=pro29b}]" > /dev/null

  # --- nlb-cross-zone: cross-zone on, healthy targets in each AZ, heavy bytes ---
  nlb_vpc=$(p29 ec2 create-vpc --cidr-block 10.35.0.0/16 --query Vpc.VpcId)
  p29 ec2 create-tags --resources "$nlb_vpc" --tags Key=e2e-fixture,Value=pro29b > /dev/null
  nlb_sub_a=$(p29 ec2 create-subnet --vpc-id "$nlb_vpc" --cidr-block 10.35.20.0/25 --availability-zone "${region}a" --query Subnet.SubnetId)
  nlb_sub_b=$(p29 ec2 create-subnet --vpc-id "$nlb_vpc" --cidr-block 10.35.20.128/25 --availability-zone "${region}b" --query Subnet.SubnetId)
  nlb_sg=$(p29 ec2 create-security-group --group-name e2e-pro29b-nlb --description e2e --vpc-id "$nlb_vpc" --query GroupId)
  nlb_i1=$(p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.micro --count 1 --subnet-id "$nlb_sub_a" \
    --security-group-ids "$nlb_sg" --no-associate-public-ip-address \
    --tag-specifications "ResourceType=instance,Tags=[{Key=e2e-fixture,Value=pro29b}]" --query Instances[0].InstanceId)
  nlb_i2=$(p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.micro --count 1 --subnet-id "$nlb_sub_b" \
    --security-group-ids "$nlb_sg" --no-associate-public-ip-address \
    --tag-specifications "ResourceType=instance,Tags=[{Key=e2e-fixture,Value=pro29b}]" --query Instances[0].InstanceId)
  nlb_arn=$(p29 elbv2 create-load-balancer --name e2e-pro29b-nlb --type network --scheme internal \
    --subnets "$nlb_sub_a" "$nlb_sub_b" \
    --tags Key=e2e-fixture,Value=pro29b --query 'LoadBalancers[0].LoadBalancerArn')
  nlb_tg=$(p29 elbv2 create-target-group --name e2e-pro29b-nlb-tg --protocol TCP --port 80 --vpc-id "$nlb_vpc" \
    --target-type instance --health-check-protocol TCP --query TargetGroups[0].TargetGroupArn)
  p29 elbv2 register-targets --target-group-arn "$nlb_tg" --targets Id="$nlb_i1" Id="$nlb_i2" > /dev/null
  p29 elbv2 create-listener --load-balancer-arn "$nlb_arn" --protocol TCP --port 80 \
    --default-actions Type=forward,TargetGroupArn="$nlb_tg" > /dev/null
  p29 elbv2 modify-load-balancer-attributes --load-balancer-arn "$nlb_arn" \
    --attributes Key=load_balancing.cross_zone.enabled,Value=true > /dev/null
  nlb_name=e2e-pro29b-nlb

  python3 - "$dir" "$region" "$ep_vpc" "$vpce" "$att_a" "$att_b" "$nlb_arn" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import re
import sys

output, region, ep_vpc, vpce, att_a, att_b, nlb_arn = sys.argv[1:]
now = datetime.now(timezone.utc)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
end = midnight
if end == now:
    end -= timedelta(days=1)
# Two UTC days so a scan on a midnight boundary still covers NLB/TGW readers.
metric_days = [end - timedelta(days=d) for d in (1, 2)]
bytes_per_gib = float(1 << 30)
nlb_dim = re.search(r":loadbalancer/(.+)$", nlb_arn).group(1)

def point(metric, value, at, **dims):
    return {"MetricName": metric, "Value": value, "Timestamp": at.isoformat(),
            "Dimensions": [{"Name": name, "Value": value} for name, value in dims.items()]}

def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i:i + 250]))

write_batches("flow", [point("IncomingBytes", 40 * bytes_per_gib, now - timedelta(hours=6),
                              LogGroupName="/e2e/pro29b/flow-dup")])

svc = f"com.amazonaws.{region}.ssm"
write_batches("vpce", [point("BytesProcessed", 6e9, now - timedelta(hours=3),
                             **{"Endpoint Type": "Interface", "Service Name": svc,
                                "VPC Endpoint Id": vpce, "VPC Id": ep_vpc})])

# The Transit Gateway reader looks at the last 24 hours (-usage-days 0), so
# its points sit inside that window; the NLB reader takes whole UTC days.
tgw_pts, nlb_pts = [], []
for att in (att_a, att_b):
    for metric in ("BytesIn", "BytesOut"):
        tgw_pts.append(point(metric, 8e8, now - timedelta(hours=2), TransitGatewayAttachment=att))
for day in metric_days:
    nlb_pts.append(point("ProcessedBytes", 25e9, day + timedelta(minutes=5), LoadBalancer=nlb_dim))
write_batches("tgw", tgw_pts)
write_batches("nlb", nlb_pts)
PY
  for batch in "$dir/flow-"*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/Logs --metric-data "file://$batch"
  done
  for batch in "$dir/vpce-"*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/PrivateLinkEndpoints --metric-data "file://$batch"
  done
  for batch in "$dir/tgw-"*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/TransitGateway --metric-data "file://$batch"
  done
  for batch in "$dir/nlb-"*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/NetworkELB --metric-data "file://$batch"
  done

  scan_pro29b before

  # Partial: cosmetic or non-fixing changes; each finding must stay (no pending lists here).
  p29 ec2 create-tags --resources "$dup_fl" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 ec2 create-tags --resources "$vpce" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 ec2 create-tags --resources "$tgw" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 elbv2 add-tags --resource-arns "$nlb_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  scan_pro29b partial

  p29 ec2 delete-flow-logs --flow-log-ids "$dup_fl" > /dev/null
  p29 ec2 modify-vpc-endpoint --vpc-endpoint-id "$vpce" --remove-subnet-ids "$ep_sub_c" > /dev/null
  p29 ec2 delete-transit-gateway-vpc-attachment --transit-gateway-attachment-id "$att_a" > /dev/null
  p29 ec2 delete-transit-gateway-vpc-attachment --transit-gateway-attachment-id "$att_b" > /dev/null
  p29 elbv2 modify-load-balancer-attributes --load-balancer-arn "$nlb_arn" \
    --attributes Key=load_balancing.cross_zone.enabled,Value=false > /dev/null
  scan_pro29b fixed

  python3 - "$dir" "$region" "$dup_fl" "$fl_sub" "$vpce" "$ep_sub_c" "$ep_vpc" "$tgw" "$vpc_a" "$vpc_b" \
    "$att_a" "$att_b" "$nlb_name" <<'PY'
import json
import math
from pathlib import Path
import sys

(output, region, dup_fl, fl_sub, vpce, ep_sub_c, ep_vpc, tgw, vpc_a, vpc_b, att_a, att_b, nlb_name) = sys.argv[1:]
output = Path(output)
before, partial, fixed = (json.loads((output / f"{stage}.json").read_text()) for stage in ("before", "partial", "fixed"))
for run in (before, partial, fixed):
    assert run["plan"] == "team" and run["regions"] == [region], (run["plan"], run["regions"])

BYTES_PER_GIB = float(1 << 30)
HOURS_PER_MONTH = 730.0
ENDPOINT_HOUR = 0.01
TGW_ATTACHMENT_HOUR = 0.05
INTER_AZ_GB = 0.01
INGEST_TIERS = [(0, 10 * 1024, 0.50), (10 * 1024, 30 * 1024, 0.25),
                 (30 * 1024, 50 * 1024, 0.10), (50 * 1024, None, 0.05)]
FLOW_INGEST_GIB = 40.0
USAGE_WINDOW = 1  # -usage-days 0 still reads one day of metrics
NLB_DAY_BYTES = 25e9

def tiered_gb_cost(gb, prior=0.0):
    cost = 0.0
    left = gb
    cursor = prior
    for begin, end, rate in INGEST_TIERS:
        if left <= 0:
            break
        top = end if end is not None else cursor + left + 1024
        span = top - max(begin, cursor)
        if span <= 0:
            continue
        take = min(left, span)
        cost += take * rate
        left -= take
        cursor += take
    return cost

def matches(report, check, key):
    return [f for f in report.get("findings", []) if f["check"] == check and f.get("key", f["resource"]) == key]

flow_amt = tiered_gb_cost(FLOW_INGEST_GIB / USAGE_WINDOW * 30.4)
endpoint_amt = ENDPOINT_HOUR * HOURS_PER_MONTH
tgw_amt = 2 * TGW_ATTACHMENT_HOUR * HOURS_PER_MONTH
monthly_gb = NLB_DAY_BYTES / USAGE_WINDOW * 30.4 / 1e9
nlb_amt = monthly_gb * 0.5 * 2 * INTER_AZ_GB  # two zones ⇒ (N-1)/N = 1/2

# The check orders the two VPCs by ID, not by creation order.
(vpc_a, att_a), (vpc_b, att_b) = sorted([(vpc_a, att_a), (vpc_b, att_b)])

expected = {
    "flow-logs-duplicate": (dup_fl, flow_amt,
                            {"flow_log": dup_fl, "resource": fl_sub, "log_group": "/e2e/pro29b/flow-dup"}),
    "endpoint-extra-zones": (vpce, endpoint_amt,
                             {"endpoint": vpce, "vpc": ep_vpc, "remove_subnets": ep_sub_c}),
    "tgw-vpc-peering": (tgw, tgw_amt,
                        {"gateway": tgw, "vpc_a": vpc_a, "vpc_b": vpc_b, "attachment_a": att_a, "attachment_b": att_b}),
    "nlb-cross-zone": (nlb_name, nlb_amt, {"lb_name": nlb_name}),
}

original = {}
for check, (key, amount, facts) in expected.items():
    findings = matches(before, check, key)
    assert len(findings) == 1, (check, key, findings, before.get("findings"), before.get("skipped"))
    f = original[check] = findings[0]
    assert f["priced"] is True and math.isclose(f["monthly_usd"], amount, abs_tol=0.02), (check, amount, f)
    for k, v in facts.items():
        assert f["facts"].get(k) == v, (check, k, facts, f["facts"])
    assert matches(partial, check, key), (check, "partial missing", partial.get("findings"), partial.get("skipped"))
    assert not matches(fixed, check, key), (check, matches(fixed, check, key), fixed.get("skipped"))
assert partial["ledger"]["this_run_fixes"] == 0, partial["ledger"]

entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
resolved = [e for e in entries if e["check"] in expected]
assert len(resolved) == len(expected) and {e["check"] for e in resolved} == expected.keys(), resolved
for e in resolved:
    f = original[e["check"]]
    assert (e["id"], e["resource"], e["monthly_usd"]) == (f["id"], f["resource"], f["monthly_usd"]), (e, f)
    assert "back_at" not in e and any(d["id"] == e["id"] for d in fixed["diff"]["resolved"]), e

# endpoint-extra-zones, tgw-vpc-peering and nlb-cross-zone book through generic diff/ledger only.
print("E2E PASS (pro 11-29b): flow-logs-duplicate, endpoint-extra-zones, tgw-vpc-peering, nlb-cross-zone")
PY
)