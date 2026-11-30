# Sourced by e2e-moto.sh. Checks: lightsail-waste, quiet-accelerator,
# idle-client-vpn. Moto 5.2.5 has no Lightsail or Global Accelerator backend
# and no Client VPN EC2 actions; e2e-moto.sh serves those from fixture_dispatch.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29w.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29w() {
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 14 \
      -min-usd 0 -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29w'
  partial_tag=costhound-e2e=partial

  # --- lightsail-waste (empty load balancer): Usage required; GetLoadBalancers
  # complete; state active or activeImpaired; InstanceHealthSummary empty.
  # No tag/age gate. Priced at the fixed $18/mo Lightsail LB rate
  # (lightsail_pro.go; no Price List). Other Lightsail Get* answers stay empty.
  lb_name=e2e-pro29w-lb
  p29 lightsail create-load-balancer --load-balancer-name "$lb_name" --instance-port 80 \
    --tags key=e2e-fixture,value=pro29w > /dev/null
  lb_arn=$(p29 lightsail get-load-balancers --query "loadBalancers[?name=='$lb_name'].arn | [0]")

  # --- quiet-accelerator: LoadAccelerators from us-west-2 (CLI main.go
  # acceleratorFindings). Needs Enabled, Status DEPLOYED, Endpoints>0,
  # Created age >= usage-days, GAFlows and GABytes keys present at 0, and
  # HealthyEndpointCount or UnhealthyEndpointCount reporting
  # (accelerators_pro.go gaQueries + QuietAccelerator). Metrics are Sum /
  # Maximum over [now-14d, now) Period 86400 via CloudWatch us-west-2.
  # Idle-accelerator would fire if Enabled=false or Endpoints=0, so the fix
  # fully deletes the accelerator. Price: pricing.AcceleratorHour (0.025)*730.
  ga_name=e2e-pro29w-accel
  ga_arn=$(q --region us-west-2 globalaccelerator create-accelerator --name "$ga_name" --enabled \
    --tags Key=e2e-fixture,Value=pro29w --idempotency-token e2e-pro29w-accel \
    --query Accelerator.AcceleratorArn)
  ga_id=${ga_arn##*/}
  ga_listener=$(q --region us-west-2 globalaccelerator create-listener --accelerator-arn "$ga_arn" \
    --port-ranges FromPort=80,ToPort=80 --protocol TCP --idempotency-token e2e-pro29w-listener \
    --query Listener.ListenerArn)
  ga_group=$(q --region us-west-2 globalaccelerator create-endpoint-group --listener-arn "$ga_listener" \
    --endpoint-group-region "$region" --idempotency-token e2e-pro29w-group \
    --endpoint-configurations EndpointId=i-e2epro29w0001,Weight=100 \
    --query EndpointGroup.EndpointGroupArn)

  # --- idle-client-vpn: available endpoint with >=1 associated subnet,
  # Created age >= usage-days, ActiveConnectionsCount reporting with use==0
  # (no Ingress/Egress points: absent Sum series is 0). Own VPC 10.90.0.0/16
  # (no NAT/IGW/endpoints: no neighbour VPC findings). Price: n * rate * 730
  # with AmazonVPC ClientVPN-EndpointHours from the Price List fake (else
  # pricing.ClientVPNAssociationHour=0.10). Fix: describe routes, then
  # disassociate each association (commented in Fix lines; still the fix).
  vpc=$(p29 ec2 create-vpc --cidr-block 10.90.0.0/16 \
    --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29w-vpc},{Key=e2e-fixture,Value=pro29w}]' \
    --query Vpc.VpcId)
  sub=$(p29 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.90.1.0/24 --availability-zone "${region}a" \
    --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29w-sub},{Key=e2e-fixture,Value=pro29w}]' \
    --query Subnet.SubnetId)
  sg=$(p29 ec2 create-security-group --vpc-id "$vpc" --group-name e2e-pro29w-sg --description 'Pro 29w fixture' \
    --tag-specifications 'ResourceType=security-group,Tags=[{Key=Name,Value=e2e-pro29w-sg},{Key=e2e-fixture,Value=pro29w}]' \
    --query GroupId)
  # Server certificate ARN is required by CreateClientVpnEndpoint; the Client
  # VPN fake accepts it without validating ACM.
  cert_arn="arn:aws:acm:${region}:123456789012:certificate/e2e-pro29w-cert"
  cvpn_id=$(p29 ec2 create-client-vpn-endpoint --client-cidr-block 10.91.0.0/22 \
    --server-certificate-arn "$cert_arn" \
    --authentication-options "Type=certificate-authentication,MutualAuthentication={ClientRootCertificateChainArn=$cert_arn}" \
    --connection-log-options Enabled=false --vpc-id "$vpc" --security-group-ids "$sg" \
    --tag-specifications "ResourceType=client-vpn-endpoint,Tags=[{Key=Name,Value=e2e-pro29w-cvpn},{Key=e2e-fixture,Value=pro29w}]" \
    --query ClientVpnEndpointId)
  assoc_id=$(p29 ec2 associate-client-vpn-target-network --client-vpn-endpoint-id "$cvpn_id" \
    --subnet-id "$sub" --query AssociationId)

  python3 - "$dir" "$ga_id" "$cvpn_id" <<'PY'
# Tail / GA readers use Period 86400 over [now - 14*24h, now)
# (statMetrics in usage.go). Plant one point per day, midday on full UTC
# days, and one at least 2h before "now" for today's partial bucket.
# Client VPN (tail.go): ActiveConnectionsCount is reporting + use (Sum into
# ClientVPNUse). Plant zeros. Leave IngressBytes/EgressBytes absent (=0).
# Global Accelerator (accelerators_pro.go): leave NewFlowCount and
# ProcessedBytesIn/Out absent (=0). Plant HealthyEndpointCount Maximum >0
# so ga-h reporting holds (need >= usageDays-1 points).
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import sys

output, ga_id, cvpn_id = sys.argv[1:]
now = datetime.now(timezone.utc)
today = now.replace(hour=0, minute=0, second=0, microsecond=0)
stamps = [today - timedelta(days=age) + timedelta(hours=12) for age in range(14, 0, -1)]
stamps.append(max(today, now - timedelta(hours=2)))


def batch(name, dimensions, metrics):
    points = [
        {"MetricName": metric, "Value": value, "Unit": unit, "Timestamp": stamp.isoformat(),
         "Dimensions": [{"Name": dim, "Value": label} for dim, label in dimensions.items()]}
        for stamp in stamps for metric, value, unit in metrics
    ]
    Path(output, f"{name}.json").write_text(json.dumps(points))


batch("cvpn", {"Endpoint": cvpn_id}, [("ActiveConnectionsCount", 0, "Count")])
batch("ga", {"Accelerator": ga_id}, [("HealthyEndpointCount", 1, "Count")])
PY
  p29 cloudwatch put-metric-data --namespace AWS/ClientVPN --metric-data "file://$dir/cvpn.json" > /dev/null
  # Global Accelerator publishes CloudWatch in us-west-2 only.
  q --region us-west-2 cloudwatch put-metric-data --namespace AWS/GlobalAccelerator \
    --metric-data "file://$dir/ga.json" > /dev/null

  scan_pro29w before

  p29 lightsail tag-resource --resource-name "$lb_name" --tags key=costhound-e2e,value=partial > /dev/null
  q --region us-west-2 globalaccelerator tag-resource --resource-arn "$ga_arn" \
    --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 ec2 create-tags --resources "$cvpn_id" --tags Key=costhound-e2e,Value=partial > /dev/null
  lb_tag=$(p29 lightsail get-load-balancers --query "loadBalancers[?name=='$lb_name'] | [0].tags[?key=='costhound-e2e'].value | [0]")
  ga_tag=$(q --region us-west-2 globalaccelerator list-tags-for-resource --resource-arn "$ga_arn" \
    --query 'Tags[?Key==`costhound-e2e`].Value | [0]')
  cvpn_tag=$(p29 ec2 describe-client-vpn-endpoints --client-vpn-endpoint-ids "$cvpn_id" \
    --query 'ClientVpnEndpoints[0].Tags[?Key==`costhound-e2e`].Value | [0]')
  scan_pro29w partial
  partial_ledger="$dir/history/$(cut -d: -f5 <<< "$lb_arn")/ledger.json"
  if [[ -f $partial_ledger ]]; then
    cp "$partial_ledger" "$dir/partial-ledger.json"
  fi

  # Lightsail: confirm unused, then delete the load balancer.
  p29 lightsail delete-load-balancer --load-balancer-name "$lb_name" > /dev/null
  lb_left=$(p29 lightsail get-load-balancers --query "length(loadBalancers[?name=='$lb_name'])")
  # Quiet accelerator Fix order: disable, delete endpoint groups + listeners, delete.
  q --region us-west-2 globalaccelerator update-accelerator --accelerator-arn "$ga_arn" --no-enabled > /dev/null
  q --region us-west-2 globalaccelerator delete-endpoint-group --endpoint-group-arn "$ga_group" > /dev/null
  q --region us-west-2 globalaccelerator delete-listener --listener-arn "$ga_listener" > /dev/null
  q --region us-west-2 globalaccelerator delete-accelerator --accelerator-arn "$ga_arn" > /dev/null
  ga_left=$(q --region us-west-2 globalaccelerator list-accelerators \
    --query "length(Accelerators[?AcceleratorArn=='$ga_arn'])")
  # Client VPN: save routes (live Fix line), then disassociate.
  p29 ec2 describe-client-vpn-routes --client-vpn-endpoint-id "$cvpn_id" > "$dir/${cvpn_id}-routes.json"
  p29 ec2 disassociate-client-vpn-target-network --client-vpn-endpoint-id "$cvpn_id" \
    --association-id "$assoc_id" > /dev/null
  cvpn_assocs=$(p29 ec2 describe-client-vpn-target-networks --client-vpn-endpoint-id "$cvpn_id" \
    --query 'length(ClientVpnTargetNetworks[?Status.Code==`associated`])')

  scan_pro29w fixed

  python3 - "$dir" "$region" "$lb_name" "$lb_arn" "$ga_name" "$ga_arn" "$ga_id" \
    "$cvpn_id" "$assoc_id" "$lb_tag" "$ga_tag" "$cvpn_tag" \
    "$lb_left" "$ga_left" "$cvpn_assocs" "$vpc" "$sub" "$sg" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    directory, region, lb_name, lb_arn, ga_name, ga_arn, ga_id,
    cvpn_id, assoc_id, lb_tag, ga_tag, cvpn_tag,
    lb_left, ga_left, cvpn_assocs, vpc, sub, sg,
) = sys.argv[1:]
output = Path(directory)
ga_resource = f"{ga_id} ({ga_name})"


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
    ("Lightsail", "GetLoadBalancers"),
    ("EC2", "DescribeClientVpnEndpoints"),
)
detail_reads = (
    ("Lightsail", "GetInstances"), ("Lightsail", "GetStaticIps"), ("Lightsail", "GetDisks"),
    ("EC2", "DescribeClientVpnTargetNetworks"),
    ("CloudWatch", "GetMetricData"), ("Pricing", "GetProducts"),
)
# Global Accelerator is loaded once per scan from us-west-2 (region "global").
ga_reads = (
    ("GlobalAccelerator", "ListAccelerators"),
)
for run in (before, partial, fixed):
    if (run.get("plan") != "team" or run.get("regions") != [region]
            or not run.get("account") or run.get("account") != before.get("account")):
        fail(f"plan/regions/account: {run.get('plan')} {run.get('regions')} {run.get('account')}", run)
    if any(skip.get("what") == "pricing:GetProducts" for skip in (run.get("skipped") or [])):
        fail("Price List read failed", run)
    calls = (run.get("run") or {}).get("calls") or []
    for service, op in list_reads + ga_reads + (() if run is fixed else detail_reads):
        if service == "GlobalAccelerator":
            reads = [c for c in calls if (c.get("service"), c.get("operation")) == (service, op)
                     or (c.get("operation") == op and "globalaccelerator" in (c.get("service") or "").lower())]
            # Call log may name the service "Global Accelerator".
            if not reads:
                reads = [c for c in calls if c.get("operation") == op]
        else:
            reads = [c for c in calls if (c.get("service"), c.get("operation"), c.get("region")) == (service, op, region)]
            if not reads and service == "CloudWatch":
                reads = [c for c in calls if c.get("operation") == op]
        if not any(c.get("outcome") == "ok" for c in reads):
            fail(f"expected successful {service} {op} through the read-only guard, got {reads}", run)
    for call in calls:
        if call.get("outcome") == "refused" or not call.get("operation", "").startswith(
            ("Describe", "List", "Get", "Head", "BatchGet", "Lookup", "Search")
        ):
            fail(f"unexpected AWS call from scan: {call}", run)

if (lb_tag, ga_tag, cvpn_tag) != ("partial",) * 3:
    fail(f"partial tags were not applied: {lb_tag!r}, {ga_tag!r}, {cvpn_tag!r}", partial)
if (lb_left, ga_left, cvpn_assocs) != ("0", "0", "0"):
    fail(f"fixture fix state: Lightsail remaining={lb_left!r}, GA remaining={ga_left!r}, "
         f"Client VPN associations={cvpn_assocs!r}", fixed)

# lightsail-waste LB: fixed $18 (lightsail_pro.go). quiet-accelerator:
# pricing.AcceleratorHour 0.025 * HoursPerMonth 730. idle-client-vpn: 1
# association * AmazonVPC ClientVPN-EndpointHours 0.10 (live list checked 2026-11-30;
# matches pricing.ClientVPNAssociationHour) * 730.
hours = 730
priced = {
    # match_key is Finding.Key after withDefaults (meta.go): ARN for Lightsail,
    # accelerator ID (before the space) for quiet-accelerator, endpoint ID for CVPN.
    "lightsail-waste": (
        lb_arn, region, lb_name, 18.0, "medium",
        {"arn": lb_arn, "resource_type": "LoadBalancer"},
        "Lightsail load balancer has no registered instances",
        "Lightsail GetLoadBalancers reports an active load balancer with an empty instance health summary",
        "# Confirm it is no longer needed and remove dependent DNS records before deleting the load balancer.",
    ),
    "quiet-accelerator": (
        ga_id, "global", ga_resource, 0.025 * hours, "medium",
        {"accelerator": ga_name, "state": "enabled", "listeners": "1", "endpoints": "1", "window_days": "14"},
        "no new flow and no byte in or out in 14 days",
        "CloudWatch AWS/GlobalAccelerator (us-west-2) over 14 days: NewFlowCount and ProcessedBytesIn/Out never above 0",
        "# deleting releases its static IP addresses for good",
    ),
    "idle-client-vpn": (
        cvpn_id, region, cvpn_id, 1 * 0.10 * hours, "medium",
        {"endpoint": cvpn_id, "associations": assoc_id, "window_days": "14"},
        "Client VPN endpoint with 1 subnet association(s) and no connections or traffic in the last 14 days",
        "CloudWatch AWS/ClientVPN over 14 day(s): ActiveConnectionsCount 0 in every sample, no IngressBytes or EgressBytes",
        "# disassociating stops the hourly charge and keeps the endpoint",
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
        if finding.get("resource") != name or finding.get("confidence") != confidence or detail not in finding.get("detail", ""):
            fail(f"{check}: unexpected fixture name, confidence or detail", run)
        if not any(evidence in entry for entry in (finding.get("evidence") or [])):
            fail(f"{check}: expected evidence containing {evidence!r}", run)
        if not any(entry.startswith(fix) for entry in (finding.get("fix") or [])):
            fail(f"{check}: expected fix starting with {fix!r}", run)
        for field, value in facts.items():
            if (finding.get("facts") or {}).get(field) != value:
                fail(f"{check}: expected fact {field}={value!r}", run)
    finding_id = orig.get("id")
    if not finding_id or (again.get("id"), again.get("monthly_usd")) != (finding_id, orig.get("monthly_usd")):
        fail(f"{check}: retagging changed the finding ID or amount", partial)
    originals[finding_id] = orig
    if matches(fixed, check, resource, finding_region):
        fail(f"{check}: finding survived its fix", fixed)
    rows = [f for f in resolved if f.get("id") == finding_id]
    if len(rows) != 1 or rows[0].get("monthly_usd") != orig.get("monthly_usd"):
        fail(f"{check}: expected one matching diff.resolved entry, got {rows}", fixed)

if len(originals) != len(priced):
    fail("before: fixture finding IDs must be distinct", before)
for run, expected in ((before, originals), (partial, originals), (fixed, {})):
    for finding in run.get("findings") or []:
        labels = (finding.get("key", ""), finding.get("resource", ""), *(finding.get("facts") or {}).values())
        if finding.get("id") not in expected and any(
            "e2e-pro29w-" in label or any(ref in label for ref in (vpc, sub, sg, ga_arn, ga_id, cvpn_id, lb_arn))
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

# Readable disappearance keeps the original finding (diff_pro.go:226).
# The ledger books its positive priced amount once (ledger_pro.go:168,178,207).
# idle-client-vpn: after disassociate the endpoint has no associations, so it
# is absent from Tail.ClientVPNs (not Unjudged); that is a deletion-style fix
# (diff_pro_test.go IdleUnjudgedBusyStoppedDeleted).
entries = load_json(output / "history" / before["account"] / "ledger.json", fixed) or []
for finding_id, orig in originals.items():
    booked = [e for e in entries if e.get("id") == finding_id]
    fields = ("check", "region", "resource", "monthly_usd")
    if len(booked) != 1 or any(booked[0].get(field) != orig.get(field) for field in fields):
        fail(f"{orig.get('check')}: expected one matching ledger entry, got {booked}", fixed)

print("E2E PASS (pro 11-29w): lightsail-waste, quiet-accelerator, idle-client-vpn")
PY
)
