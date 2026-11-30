# Sourced by e2e-moto.sh after e2e-pro29m.sh. Pro checks: public-ipv4-in-use,
# waf-unused-web-acl, idle-transfer-server, idle-rds-proxy.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29n.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29n() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29n'
  # Own CIDRs (29m uses 10.53-10.55): public IPv4 10.56, RDS proxy 10.57.
  ipv4_vpc=$(p29 ec2 create-vpc --cidr-block 10.56.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29n-ipv4-vpc},{Key=e2e-fixture,Value=pro29n}]" \
    --query Vpc.VpcId)
  ipv4_sub=$(p29 ec2 create-subnet --vpc-id "$ipv4_vpc" --cidr-block 10.56.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29n-ipv4-sub},{Key=e2e-fixture,Value=pro29n}]" \
    --query Subnet.SubnetId)
  # public-ipv4-in-use (paid.go): Usage non-nil; PublicENI with PublicIp, IpOwnerId=amazon
  # (auto-assigned, not account-owned EIP), Attachment.InstanceId set. RDS path unused here.
  # idle-ip only judges Elastic IPs (Addresses), so auto-assigned stays clear of it.
  # idle-ec2 needs CPU series reporting: without planted CPU metrics it stays unjudged.
  p29 ec2 modify-subnet-attribute --subnet-id "$ipv4_sub" --map-public-ip-on-launch > /dev/null
  ami=$(p29 ec2 describe-images --owners amazon --query "Images[?Platform!='windows'] | [0].ImageId")
  # gp3 root volume: moto's default gp2 would add a gp2-to-gp3 finding that the fix
  # (terminating the instance) also books, and this part checks exactly its own four.
  ami_root=$(p29 ec2 describe-images --image-ids "$ami" --query 'Images[0].RootDeviceName')
  ipv4_inst=$(p29 ec2 run-instances --image-id "$ami" --instance-type t3.micro --count 1 \
    --block-device-mappings "[{\"DeviceName\":\"$ami_root\",\"Ebs\":{\"VolumeType\":\"gp3\",\"VolumeSize\":8,\"DeleteOnTermination\":true}}]" \
    --subnet-id "$ipv4_sub" --associate-public-ip-address \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29n-ipv4},{Key=e2e-fixture,Value=pro29n}]" \
    --query 'Instances[0].InstanceId')

  # waf-unused-web-acl (round_p_pro.go): Usage non-nil; WebACL not Unjudged, not Attached;
  # priced when !WAFBillsResourcesFrom(now) (before 2027-02-01), Rules>=0, WAFACLMonth>0
  # (and WAFRuleMonth>0 only if Rules>0). REGIONAL: ListResourcesForWebACL empty for every
  # ResourceType. Zero rules so only WebACLV2 is required. No other check owns web ACLs.
  waf_name=e2e-pro29n-waf
  p29 wafv2 create-web-acl --name "$waf_name" --scope REGIONAL \
    --default-action 'Allow={}' \
    --visibility-config SampledRequestsEnabled=true,CloudWatchMetricsEnabled=true,MetricName=e2epro29nwaf \
    --tags "$tag" > /dev/null
  waf_id=$(p29 wafv2 list-web-acls --scope REGIONAL --query "WebACLs[?Name=='$waf_name'].Id | [0]")
  waf_arn=$(p29 wafv2 list-web-acls --scope REGIONAL --query "WebACLs[?Name=='$waf_name'].ARN | [0]")

  # idle-transfer-server (migration_pro.go): Migration non-nil; Described; Idle =
  # OFFLINE or (ONLINE and QuietOnline); TransferHourly read. OFFLINE via moto
  # e2e-state=stopped shim (e2e-moto.sh). SERVICE_MANAGED with 0 users. No metrics.
  # Base e2e Transfer (also OFFLINE) may appear as an extra finding; assertions key on ours.
  xfer_id=$(p29 transfer create-server --domain S3 --endpoint-type PUBLIC \
    --identity-provider-type SERVICE_MANAGED --protocols SFTP \
    --tags Key=e2e-fixture,Value=pro29n Key=e2e-state,Value=stopped --query ServerId)
  xfer_arn="arn:aws:transfer:${region}:123456789012:server/${xfer_id}"

  # idle-rds-proxy (round_p_pro.go): Status available; RDSProxyLooksIdle (ClientConnections
  # Maximum 0 + Reporting completeDays); Created not after window start; priced when
  # targets known, not serverless, RDSProxyVCPUHour>0, class vCPUs known.
  # Own IAM role + secret + DB (do not borrow). idle-rds on the target stays unjudged
  # without planted DB connection metrics.
  proxy_vpc=$(p29 ec2 create-vpc --cidr-block 10.57.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29n-proxy-vpc},{Key=e2e-fixture,Value=pro29n}]" \
    --query Vpc.VpcId)
  proxy_suba=$(p29 ec2 create-subnet --vpc-id "$proxy_vpc" --cidr-block 10.57.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29n-proxy-a},{Key=e2e-fixture,Value=pro29n}]" \
    --query Subnet.SubnetId)
  proxy_subb=$(p29 ec2 create-subnet --vpc-id "$proxy_vpc" --cidr-block 10.57.2.0/24 --availability-zone "${region}b" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29n-proxy-b},{Key=e2e-fixture,Value=pro29n}]" \
    --query Subnet.SubnetId)
  proxy_sg=$(p29 ec2 create-security-group --group-name e2e-pro29n-proxy-sg --description e2e-pro29n-proxy \
    --vpc-id "$proxy_vpc" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=e2e-fixture,Value=pro29n}]" \
    --query GroupId)
  p29 rds create-db-subnet-group --db-subnet-group-name e2e-pro29n-proxy-subg \
    --db-subnet-group-description e2e-pro29n --subnet-ids "$proxy_suba" "$proxy_subb" \
    --tags "$tag" > /dev/null
  proxy_role=$(p29 iam create-role --role-name e2e-pro29n-proxy-role --tags "$tag" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"rds.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
    --query Role.Arn)
  sm_arn=$(p29 secretsmanager create-secret --name e2e-pro29n-db-cred \
    --secret-string '{"username":"e2e","password":"e2e-proxy-pwd-1"}' --tags "$tag" --query ARN)
  proxy_db=e2e-pro29n-proxy-db
  p29 rds create-db-instance --db-instance-identifier "$proxy_db" --db-instance-class db.t4g.medium \
    --engine mysql --engine-version 8.0.36 --allocated-storage 20 --storage-type gp3 \
    --master-username e2e --master-user-password e2e-proxy-pwd-1 \
    --db-subnet-group-name e2e-pro29n-proxy-subg --vpc-security-group-ids "$proxy_sg" \
    --no-publicly-accessible --tags "$tag" > /dev/null
  proxy_name=e2e-pro29n-proxy
  p29 rds create-db-proxy --db-proxy-name "$proxy_name" --engine-family MYSQL \
    --auth AuthScheme=SECRETS,SecretArn="$sm_arn",IAMAuth=DISABLED \
    --role-arn "$proxy_role" --vpc-subnet-ids "$proxy_suba" "$proxy_subb" \
    --vpc-security-group-ids "$proxy_sg" --tags "$tag" > /dev/null
  p29 rds register-db-proxy-targets --db-proxy-name "$proxy_name" \
    --db-instance-identifiers "$proxy_db" > /dev/null
  proxy_arn=$(p29 rds describe-db-proxies --db-proxy-name "$proxy_name" --query 'DBProxies[0].DBProxyArn')

  python3 - "$dir" "$region" "$proxy_name" <<'PY'
# Metric windows:
# idle-rds-proxy (loadProxyDAXMetrics → readStatMetrics completeDays): end=today
#   00:00 UTC, start=end-max(usageDays,1)d, Period 86400, Maximum. With
#   -usage-days 0 that is yesterday's full UTC day. Plant one ClientConnections=0
#   at yesterday 00:00 UTC (Reporting needs the point; absent fails coverage).
# public-ipv4 / waf / transfer: no CloudWatch.
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

(output, region, proxy_name) = sys.argv[1:]
now = datetime.now(timezone.utc)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
proxy_day = midnight - timedelta(days=1)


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


write_batches(
    "proxy",
    [point("ClientConnections", 0.0, proxy_day, [("ProxyName", proxy_name)])],
)
PY

  for batch in "$dir"/proxy-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/RDS --metric-data "file://$batch"
  done

  scan_pro29n before

  p29 ec2 create-tags --resources "$ipv4_inst" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 wafv2 tag-resource --resource-arn "$waf_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  # Moto's Transfer Family has no TagResource (NotImplementedError): the server stays
  # unchanged in this step, which still proves the finding remains until the fix.
  p29 rds add-tags-to-resource --resource-name "$proxy_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  scan_pro29n partial

  # public-ipv4-in-use Fix (paid.go): modify-subnet-attribute --no-map-public-ip-on-launch
  # only stops new launches; running instances keep theirs. Terminate the fixture
  # instance so the auto-assigned ENI (and finding) go away.
  p29 ec2 modify-subnet-attribute --subnet-id "$ipv4_sub" --no-map-public-ip-on-launch > /dev/null
  p29 ec2 terminate-instances --instance-ids "$ipv4_inst" > /dev/null

  # waf-unused-web-acl Fix (round_p_pro.go): commented delete-web-acl with lock token.
  waf_lock=$(p29 wafv2 get-web-acl --name "$waf_name" --scope REGIONAL --id "$waf_id" --query LockToken)
  p29 wafv2 delete-web-acl --name "$waf_name" --scope REGIONAL --id "$waf_id" --lock-token "$waf_lock" > /dev/null

  # idle-transfer-server Fix (migration_pro.go): commented delete-server.
  p29 transfer delete-server --server-id "$xfer_id" > /dev/null

  # idle-rds-proxy Fix (round_p_pro.go): commented delete-db-proxy.
  p29 rds delete-db-proxy --db-proxy-name "$proxy_name" > /dev/null

  scan_pro29n fixed

  python3 - "$dir" "$region" "$ipv4_inst" "$ipv4_sub" "$waf_name" "$waf_arn" "$waf_id" "$xfer_id" "$proxy_name" "$proxy_arn" "$proxy_db" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    output,
    region,
    ipv4_inst,
    ipv4_sub,
    waf_name,
    waf_arn,
    waf_id,
    xfer_id,
    proxy_name,
    proxy_arn,
    proxy_db,
) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# AmazonVPC PublicIPv4:InUseAddress: fixture region returns no offer → Book.Fill
# keeps IPv4Hour=0.005 (pricing/book.go); PublicIPv4Monthly = 0.005*730 = 3.65.
IPV4_MONTH = 0.005 * HOURS
IPV4_COUNT = 1
# awswaf WebACLV2 (live us-east-1 list, checked 2026-11-30): $5/mo ACL, 0 rules.
WAF_ACL = 5.0
WAF_RULES = 0
# AWSTransfer ProtocolHours SFTP:S3 (live us-east-1 list, checked 2026-11-30):
# $0.30/hour (same figure as migration_usage_pro_test.go).
XFER_HOUR = 0.30
# AmazonRDS RDS:ProxyUsage (live us-east-1 list, checked 2026-11-30): $0.015/vCPU-hour
# (round_p_pro_test.go); db.t4g.medium vcpu=2 → billable max(2,2)=2.
PROXY_VCPU_HOUR = 0.015
PROXY_VCPUS = 2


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

ipv4_finding_key = "ec2-auto-assigned-ipv4"
waf_key = waf_arn
xfer_key = xfer_id
proxy_key = proxy_arn or proxy_name

ipv4_amt = IPV4_COUNT * IPV4_MONTH
waf_amt = WAF_ACL + WAF_RULES * 1.0
xfer_amt = XFER_HOUR * HOURS
proxy_amt = PROXY_VCPU_HOUR * PROXY_VCPUS * HOURS

checks = {}

orig_ipv4 = one(before, "public-ipv4-in-use", ipv4_finding_key)
checks["public-ipv4-in-use"] = (ipv4_finding_key, orig_ipv4)
if not orig_ipv4.get("priced") or not math.isclose(orig_ipv4.get("monthly_usd", 0), ipv4_amt, abs_tol=0.08):
    fail(f"public-ipv4-in-use amount want {ipv4_amt:.4f} got {orig_ipv4.get('monthly_usd')}", before)
if ipv4_inst not in (orig_ipv4.get("facts", {}).get("instance_ids") or ""):
    fail(f"public-ipv4-in-use fact instance_ids missing {ipv4_inst!r}: {orig_ipv4.get('facts')}", before)
# Only our patched amazon-owned ENI should be in this finding (moto defaults IpOwnerId=account).
if (orig_ipv4.get("facts", {}).get("instance_ids") or "").split() != [ipv4_inst]:
    fail(f"public-ipv4-in-use unexpected instances: {orig_ipv4.get('facts')}", before)

orig_waf = one(before, "waf-unused-web-acl", waf_key)
checks["waf-unused-web-acl"] = (waf_key, orig_waf)
if not orig_waf.get("priced") or not math.isclose(orig_waf.get("monthly_usd", 0), waf_amt, abs_tol=0.08):
    fail(f"waf-unused-web-acl amount want {waf_amt:.4f} got {orig_waf.get('monthly_usd')}", before)
for k, v in {"name": waf_name, "arn": waf_arn, "scope": "REGIONAL", "rules": "0"}.items():
    if orig_waf.get("facts", {}).get(k) != v:
        fail(f"waf-unused-web-acl fact {k} want {v!r} got {orig_waf.get('facts', {}).get(k)!r}", before)

orig_xfer = one(before, "idle-transfer-server", xfer_key)
checks["idle-transfer-server"] = (xfer_key, orig_xfer)
if not orig_xfer.get("priced") or not math.isclose(orig_xfer.get("monthly_usd", 0), xfer_amt, abs_tol=0.08):
    fail(f"idle-transfer-server amount want {xfer_amt:.4f} got {orig_xfer.get('monthly_usd')}", before)
for k, v in {"transfer_server": xfer_id, "state": "OFFLINE", "protocols": "SFTP"}.items():
    if orig_xfer.get("facts", {}).get(k) != v:
        fail(f"idle-transfer-server fact {k} want {v!r} got {orig_xfer.get('facts', {}).get(k)!r}", before)

orig_proxy = one(before, "idle-rds-proxy", proxy_key)
checks["idle-rds-proxy"] = (proxy_key, orig_proxy)
if not orig_proxy.get("priced") or not math.isclose(orig_proxy.get("monthly_usd", 0), proxy_amt, abs_tol=0.08):
    fail(f"idle-rds-proxy amount want {proxy_amt:.4f} got {orig_proxy.get('monthly_usd')}", before)
for k, v in {
    "proxy": proxy_name,
    "arn": proxy_arn,
    "targets": "1",
    "window_days": "1",
}.items():
    if orig_proxy.get("facts", {}).get(k) != v:
        fail(f"idle-rds-proxy fact {k} want {v!r} got {orig_proxy.get('facts', {}).get(k)!r}", before)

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

priced = ("public-ipv4-in-use", "waf-unused-web-acl", "idle-transfer-server", "idle-rds-proxy")
entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") in priced}
if set(booked) != set(priced):
    fail(f"ledger: want {set(priced)} got {set(booked)}", fixed)
for check, e in booked.items():
    f = checks[check][1]
    if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (f.get("id"), f.get("resource"), f.get("monthly_usd")):
        fail(f"ledger mismatch {check}: {e} vs {f}", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != len(priced):
    fail(f"fixed: ledger must book {len(priced)} priced fixes", fixed)

print(
    "E2E PASS (pro 11-29n): public-ipv4-in-use, waf-unused-web-acl, idle-transfer-server, idle-rds-proxy"
)
PY
)
