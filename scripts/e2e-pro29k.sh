# Sourced by e2e-moto.sh after e2e-pro29j.sh. Pro checks: idle-tgw-attachment,
# vpn-tunnels-down, idle-resolver-endpoint, quiet-classic-lb.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29k.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29k() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29k'
  # Own CIDRs (29g uses 10.47.0.0/16): TGW 10.48, Resolver 10.49, CLB+VPN 10.50.
  tgw_vpc=$(p29 ec2 create-vpc --cidr-block 10.48.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29k-tgw-vpc},{Key=e2e-fixture,Value=pro29k}]" \
    --query Vpc.VpcId)
  tgw_sub=$(p29 ec2 create-subnet --vpc-id "$tgw_vpc" --cidr-block 10.48.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29k-tgw-sub},{Key=e2e-fixture,Value=pro29k}]" \
    --query Subnet.SubnetId)
  tgw_id=$(p29 ec2 create-transit-gateway \
    --tag-specifications "ResourceType=transit-gateway,Tags=[{Key=Name,Value=e2e-pro29k-tgw},{Key=e2e-fixture,Value=pro29k}]" \
    --query TransitGateway.TransitGatewayId)
  att_id=$(p29 ec2 create-transit-gateway-vpc-attachment --transit-gateway-id "$tgw_id" \
    --vpc-id "$tgw_vpc" --subnet-ids "$tgw_sub" \
    --tag-specifications "ResourceType=transit-gateway-attachment,Tags=[{Key=Name,Value=e2e-pro29k-att},{Key=e2e-fixture,Value=pro29k}]" \
    --query TransitGatewayVpcAttachment.TransitGatewayAttachmentId)

  rslvr_vpc=$(p29 ec2 create-vpc --cidr-block 10.49.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29k-rslvr-vpc},{Key=e2e-fixture,Value=pro29k}]" \
    --query Vpc.VpcId)
  rslvr_suba=$(p29 ec2 create-subnet --vpc-id "$rslvr_vpc" --cidr-block 10.49.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29k-rslvr-a},{Key=e2e-fixture,Value=pro29k}]" \
    --query Subnet.SubnetId)
  rslvr_subb=$(p29 ec2 create-subnet --vpc-id "$rslvr_vpc" --cidr-block 10.49.2.0/24 --availability-zone "${region}b" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29k-rslvr-b},{Key=e2e-fixture,Value=pro29k}]" \
    --query Subnet.SubnetId)
  rslvr_sg=$(p29 ec2 create-security-group --group-name e2e-pro29k-rslvr-sg --description e2e-pro29k-rslvr \
    --vpc-id "$rslvr_vpc" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=e2e-fixture,Value=pro29k}]" \
    --query GroupId)
  rslvr_id=$(p29 route53resolver create-resolver-endpoint \
    --creator-request-id e2e-pro29k-rslvr --name e2e-pro29k-rslvr \
    --security-group-ids "$rslvr_sg" --direction INBOUND \
    --ip-addresses "SubnetId=$rslvr_suba,Ip=10.49.1.10" "SubnetId=$rslvr_subb,Ip=10.49.2.10" \
    --tags "$tag" --query ResolverEndpoint.Id)
  rslvr_arn=$(p29 route53resolver get-resolver-endpoint --resolver-endpoint-id "$rslvr_id" \
    --query ResolverEndpoint.Arn)

  clb_vpc=$(p29 ec2 create-vpc --cidr-block 10.50.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29k-clb-vpc},{Key=e2e-fixture,Value=pro29k}]" \
    --query Vpc.VpcId)
  clb_sub=$(p29 ec2 create-subnet --vpc-id "$clb_vpc" --cidr-block 10.50.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29k-clb-sub},{Key=e2e-fixture,Value=pro29k}]" \
    --query Subnet.SubnetId)
  ami=$(p29 ec2 describe-images --owners amazon --query 'Images[0].ImageId')
  clb_inst=$(p29 ec2 run-instances --image-id "$ami" --instance-type t3.micro --count 1 --subnet-id "$clb_sub" \
    --no-associate-public-ip-address \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29k-clb-host},{Key=e2e-fixture,Value=pro29k}]" \
    --query 'Instances[0].InstanceId')
  clb_name=e2e-pro29k-clb
  p29 elb create-load-balancer --load-balancer-name "$clb_name" \
    --listeners Protocol=HTTP,LoadBalancerPort=80,InstanceProtocol=HTTP,InstancePort=80 \
    --subnets "$clb_sub" > /dev/null
  p29 elb add-tags --load-balancer-names "$clb_name" --tags "$tag" > /dev/null
  p29 elb register-instances-with-load-balancer --load-balancer-name "$clb_name" \
    --instances "$clb_inst" > /dev/null

  # VPN on its own VGW (not the TGW): a TGW VPN attachment would also trip idle-tgw-attachment.
  cgw_id=$(p29 ec2 create-customer-gateway --type ipsec.1 --public-ip 203.0.113.10 --bgp-asn 65000 \
    --tag-specifications "ResourceType=customer-gateway,Tags=[{Key=Name,Value=e2e-pro29k-cgw},{Key=e2e-fixture,Value=pro29k}]" \
    --query CustomerGateway.CustomerGatewayId)
  vgw_id=$(p29 ec2 create-vpn-gateway --type ipsec.1 \
    --tag-specifications "ResourceType=vpn-gateway,Tags=[{Key=Name,Value=e2e-pro29k-vgw},{Key=e2e-fixture,Value=pro29k}]" \
    --query VpnGateway.VpnGatewayId)
  p29 ec2 attach-vpn-gateway --vpn-gateway-id "$vgw_id" --vpc-id "$clb_vpc" > /dev/null
  vpn_id=$(p29 ec2 create-vpn-connection --type ipsec.1 --customer-gateway-id "$cgw_id" --vpn-gateway-id "$vgw_id" \
    --tag-specifications "ResourceType=vpn-connection,Tags=[{Key=Name,Value=e2e-pro29k-vpn},{Key=e2e-fixture,Value=pro29k}]" \
    --query VpnConnection.VpnConnectionId)

  python3 - "$dir" "$region" "$att_id" "$tgw_id" "$vpn_id" "$rslvr_id" "$clb_name" <<'PY'
# Metric windows:
# idle-tgw-attachment / vpn-tunnels-down / quiet-classic-lb: tail statMetrics
#   (usage.go) [now-max(days,1)*24h, now), Period 86400, Sum.
#   TGW BytesIn/BytesOut: plant one zero BytesIn (reporting needs a point;
#   bytes>0 is the use gate — do not plant nonzero). VPN TunnelState: one 0
#   (reporting + state). CLB: HealthyHostCount only; no RequestCount /
#   EstimatedProcessedBytes (absent = 0 traffic; a listed series means use).
# idle-resolver-endpoint: loadResolverMetrics readMetricWindow from UTC
#   midnight-ResolverDays (30) to now; EndpointHealthyENICount Maximum needs
#   one midnight point per UTC day; InboundQueryVolume Sum: plant nothing.
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

(output, region, att_id, tgw_id, vpn_id, rslvr_id, clb_name) = sys.argv[1:]
now = datetime.now(timezone.utc)
in_win = now - timedelta(hours=14)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
# ResolverDays=30; wantDays is usually 31 when end is not midnight.
rslvr_start = midnight - timedelta(days=30)


def point(metric, value, at, dims):
    return {
        "MetricName": metric,
        "Value": value,
        "Timestamp": at.isoformat(),
        "Dimensions": [{"Name": k, "Value": v} for k, v in dims],
    }


def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i : i + 250]))


# One zero BytesIn with TransitGatewayAttachment dim: reporting + AttachmentBytes=0.
write_batches(
    "tgw",
    [point("BytesIn", 0.0, in_win, [("TransitGatewayAttachment", att_id)])],
)

# TunnelState 0: every tunnel down; ListMetrics discovers VpnId.
write_batches(
    "vpn",
    [point("TunnelState", 0.0, in_win, [("VpnId", vpn_id)])],
)

# HealthyHostCount proves the CLB series exist; leave traffic metrics absent.
write_batches(
    "clb",
    [point("HealthyHostCount", 1.0, in_win, [("LoadBalancerName", clb_name)])],
)

# Exactly wantDays midnight Maximum samples (usage.go wantDays: end not on
# midnight ⇒ +1). Extra days fail the len(coverage)==wantDays gate.
want_days = int((now - rslvr_start).total_seconds() // 86400)
if now != midnight:
    want_days += 1
health = [
    point("EndpointHealthyENICount", 2.0, rslvr_start + timedelta(days=i), [("EndpointId", rslvr_id)])
    for i in range(want_days)
]
write_batches("rslvr-health", health)
PY

  for batch in "$dir"/tgw-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/TransitGateway --metric-data "file://$batch"
  done
  for batch in "$dir"/vpn-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/VPN --metric-data "file://$batch"
  done
  for batch in "$dir"/clb-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/ELB --metric-data "file://$batch"
  done
  for batch in "$dir"/rslvr-health-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/Route53Resolver --metric-data "file://$batch"
  done

  scan_pro29k before

  p29 ec2 create-tags --resources "$att_id" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 ec2 create-tags --resources "$vpn_id" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 route53resolver tag-resource --resource-arn "$rslvr_arn" \
    --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 elb add-tags --load-balancer-names "$clb_name" --tags Key=costhound-e2e,Value=partial > /dev/null
  scan_pro29k partial

  # idle-tgw-attachment Fix: delete-transit-gateway-vpc-attachment (internal/checks/tail.go).
  p29 ec2 delete-transit-gateway-vpc-attachment --transit-gateway-attachment-id "$att_id" > /dev/null
  # vpn-tunnels-down Fix lines are comments only (tail.go); delete removes the connection.
  # ListMetrics shim in e2e-moto.sh hides TunnelState for deleted pro29k VPNs (moto keeps the series).
  p29 ec2 delete-vpn-connection --vpn-connection-id "$vpn_id" > /dev/null
  # idle-resolver-endpoint Fix lines are comments only (migration_pro.go); delete removes it.
  p29 route53resolver delete-resolver-endpoint --resolver-endpoint-id "$rslvr_id" > /dev/null
  # quiet-classic-lb Fix: delete-load-balancer (tail.go).
  p29 elb delete-load-balancer --load-balancer-name "$clb_name" > /dev/null

  scan_pro29k fixed

  python3 - "$dir" "$region" "$att_id" "$tgw_id" "$tgw_vpc" "$vpn_id" "$rslvr_id" "$clb_name" <<'PY'
import json
import math
from pathlib import Path
import sys

(output, region, att_id, tgw_id, tgw_vpc, vpn_id, rslvr_id, clb_name) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# idle-tgw-attachment: AttachmentHour unset → pricing.TGWAttachmentHour (tail_pro.go).
TGW_HOUR = 0.05
# quiet-classic-lb: Book.LBHour["classic"] built-in (pricing/book.go).
CLB_HOUR = 0.025
# idle-resolver-endpoint: AmazonRoute53 ResolverNetworkInterface from the fake
# (e2e-moto.sh); TO VERIFY vs live Price List us-east-1.
RSLVR_HOUR = 0.125
RSLVR_IPS = 2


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

tgw_amt = TGW_HOUR * HOURS
clb_amt = CLB_HOUR * HOURS
rslvr_amt = RSLVR_IPS * RSLVR_HOUR * HOURS

checks = {}

orig_tgw = one(before, "idle-tgw-attachment", att_id)
checks["idle-tgw-attachment"] = (att_id, orig_tgw)
if not orig_tgw.get("priced") or not math.isclose(orig_tgw.get("monthly_usd", 0), tgw_amt, abs_tol=0.08):
    fail(f"idle-tgw-attachment amount want {tgw_amt:.4f} got {orig_tgw.get('monthly_usd')}", before)
for k, v in {
    "attachment": att_id,
    "gateway": tgw_id,
    "type": "vpc",
    "resource": tgw_vpc,
    "window_days": "1",
}.items():
    if orig_tgw.get("facts", {}).get(k) != v:
        fail(f"idle-tgw-attachment fact {k} want {v!r}", before)

# vpn-tunnels-down: unpriced by design (internal/checks/pricing.go:18).
orig_vpn = one(before, "vpn-tunnels-down", vpn_id)
checks["vpn-tunnels-down"] = (vpn_id, orig_vpn)
if orig_vpn.get("priced") or orig_vpn.get("monthly_usd", 0) != 0:
    fail("vpn-tunnels-down must be unpriced on the report", before)
for k, v in {"vpn_connection": vpn_id, "window_days": "1"}.items():
    if orig_vpn.get("facts", {}).get(k) != v:
        fail(f"vpn-tunnels-down fact {k} want {v!r}", before)

orig_rslvr = one(before, "idle-resolver-endpoint", rslvr_id)
checks["idle-resolver-endpoint"] = (rslvr_id, orig_rslvr)
if not orig_rslvr.get("priced") or not math.isclose(orig_rslvr.get("monthly_usd", 0), rslvr_amt, abs_tol=0.08):
    fail(f"idle-resolver-endpoint amount want {rslvr_amt:.4f} got {orig_rslvr.get('monthly_usd')}", before)
for k, v in {
    "resolver_endpoint": rslvr_id,
    "resolver_name": "e2e-pro29k-rslvr",
    "direction": "INBOUND",
    "interfaces": "2",
    "window_days": "30",
}.items():
    if orig_rslvr.get("facts", {}).get(k) != v:
        fail(f"idle-resolver-endpoint fact {k} want {v!r}", before)

orig_clb = one(before, "quiet-classic-lb", clb_name)
checks["quiet-classic-lb"] = (clb_name, orig_clb)
if not orig_clb.get("priced") or not math.isclose(orig_clb.get("monthly_usd", 0), clb_amt, abs_tol=0.08):
    fail(f"quiet-classic-lb amount want {clb_amt:.4f} got {orig_clb.get('monthly_usd')}", before)
for k, v in {"lb_name": clb_name, "window_days": "1"}.items():
    if orig_clb.get("facts", {}).get(k) != v:
        fail(f"quiet-classic-lb fact {k} want {v!r}", before)
if not (orig_clb.get("facts", {}).get("dns_name") or "").startswith(clb_name):
    fail(f"quiet-classic-lb dns_name missing prefix {clb_name!r}", before)

for check, (key, _f) in checks.items():
    if not matches(partial, check, key):
        fail(f"partial {check}: finding must remain", partial)
if partial.get("ledger", {}).get("this_run_fixes", 0) != 0:
    fail("partial: must not book", partial)

for check, (key, _f) in checks.items():
    if matches(fixed, check, key):
        fail(f"fixed {check}: finding must be gone", fixed)

resolved = sorted(fixed.get("diff", {}).get("resolved") or [], key=lambda d: d.get("id", ""))
for check, (_key, orig) in checks.items():
    if not any(d.get("id") == orig.get("id") for d in resolved):
        fail(f"fixed {check}: missing from diff.resolved", fixed)

# ledger_pro.go:158 skips unpriced resolved findings (vpn-tunnels-down).
priced = ("idle-tgw-attachment", "idle-resolver-endpoint", "quiet-classic-lb")
entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") in priced}
if set(booked) != set(priced):
    fail(f"ledger: want {set(priced)} got {set(booked)}", fixed)
for check, e in booked.items():
    f = checks[check][1]
    if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (f.get("id"), f.get("resource"), f.get("monthly_usd")):
        fail(f"ledger mismatch {check}: {e} vs {f}", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != len(priced):
    fail(f"fixed: ledger must book {len(priced)} priced fixes (vpn unpriced: pricing.go:18, ledger_pro.go:158)", fixed)
if any(e.get("check") == "vpn-tunnels-down" for e in entries):
    fail("fixed: vpn-tunnels-down must not book", fixed)

print(
    "E2E PASS (pro 11-29k): idle-tgw-attachment, vpn-tunnels-down, idle-resolver-endpoint, quiet-classic-lb"
)
PY
)
