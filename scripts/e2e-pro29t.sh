# Sourced by e2e-moto.sh after e2e-pro29s.sh. Checks: cloudfront-dedicated-ip-ssl,
# emr-prev-gen-instances, ec2-sqlserver-overprovisioned, unused-shield-advanced.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29t.XXXXXX)
  p29() { q --region "$region" "$@"; }
  # None of these four readers need a multi-day CloudWatch window.
  scan_pro29t() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29t'
  partial_tag='Key=costhound-e2e,Value=partial'
  # Own CIDRs (29s uses 10.74): EMR 10.78, SQL 10.79.

  # --- cloudfront-dedicated-ip-ssl (cloudfront_pro.go): Usage + DedicatedIPCertificates
  # from LoadCloudFrontDedicatedIP (cli/main_cloudfront_pro.go → global region).
  # Returns nothing when: no Usage; ViewerCertificate nil; CloudFrontDefaultCertificate
  # true; SSLSupportMethod != vip; missing cert id or distribution id (skips the
  # whole ListDistributions read). No tag/age/metric gate. Priced at the built-in
  # $600/mo (cloudfront_pro.go:20). Fix: switch every listed distribution to SNI.
  # No other check owns dedicated-IP SSL.
  cf_cert='arn:aws:acm:us-east-1:123456789012:certificate/e2e-pro29t-dedicated'
  cat > "$dir/cf-create.json" <<EOF
{
  "CallerReference": "e2e-pro29t-cf-1",
  "Comment": "e2e-pro29t-dedicated-ip",
  "Enabled": true,
  "Origins": {"Quantity": 1, "Items": [{
    "Id": "e2e-pro29t-origin",
    "DomainName": "e2e-pro29t.example.com",
    "CustomOriginConfig": {
      "HTTPPort": 80, "HTTPSPort": 443, "OriginProtocolPolicy": "http-only"
    }
  }]},
  "DefaultCacheBehavior": {
    "TargetOriginId": "e2e-pro29t-origin",
    "ViewerProtocolPolicy": "allow-all",
    "TrustedSigners": {"Enabled": false, "Quantity": 0},
    "ForwardedValues": {"QueryString": false, "Cookies": {"Forward": "none"}}
  },
  "ViewerCertificate": {
    "CloudFrontDefaultCertificate": false,
    "ACMCertificateArn": "$cf_cert",
    "SSLSupportMethod": "vip",
    "MinimumProtocolVersion": "TLSv1.2_2021"
  }
}
EOF
  cf_id=$(p29 cloudfront create-distribution --distribution-config "file://$dir/cf-create.json" \
    --query Distribution.Id)
  cf_arn=$(p29 cloudfront get-distribution --id "$cf_id" --query Distribution.ARN)
  p29 cloudfront tag-resource --resource "$cf_arn" --tags "Items=[{Key=e2e-fixture,Value=pro29t},{Key=Name,Value=e2e-pro29t-cf}]" > /dev/null

  # --- emr-prev-gen-instances (emr_compute_pro.go): Usage.Tail.EMRCompute with
  # Running previous-generation On-Demand nodes (pricing.EC2PreviousGeneration).
  # Silent when: no Usage; ListInstances failed (Running nil → unjudged); no
  # prev-gen running nodes; Spot/unknown market (listed but unpriced); no twin
  # rate. Yields priced dollars to idle-emr when that fires. Plant no IsIdle so
  # idle-emr stays unjudged. Put auto-termination so emr-no-auto-termination
  # (pro29o shim, also gated on pro29t) does not fire. Tag EC2 nodes with
  # aws:elasticmapreduce:job-flow-id so old-instance-type / idle-attached-ebs /
  # graviton skip them. gp3 EBS avoids gp2-to-gp3. Fix lines are advisory
  # (cannot change a running group): terminate the cluster to remove the waste.
  emr_vpc=$(p29 ec2 create-vpc --cidr-block 10.78.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29t-emr-vpc},{Key=e2e-fixture,Value=pro29t}]" \
    --query Vpc.VpcId)
  emr_sub=$(p29 ec2 create-subnet --vpc-id "$emr_vpc" --cidr-block 10.78.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29t-emr-sub},{Key=e2e-fixture,Value=pro29t}]" \
    --query Subnet.SubnetId)
  p29 iam create-role --role-name e2e-pro29t-emr-service --tags "$tag" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"elasticmapreduce.amazonaws.com"},"Action":"sts:AssumeRole"}]}' > /dev/null
  p29 iam create-role --role-name e2e-pro29t-emr-ec2 --tags "$tag" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' > /dev/null
  p29 iam create-instance-profile --instance-profile-name e2e-pro29t-emr-ec2 --tags "$tag" > /dev/null
  p29 iam add-role-to-instance-profile --instance-profile-name e2e-pro29t-emr-ec2 --role-name e2e-pro29t-emr-ec2 > /dev/null
  emr_name=e2e-pro29t-emr
  emr_id=$(p29 emr create-cluster --name "$emr_name" --release-label emr-7.0.0 \
    --applications Name=Spark \
    --instance-groups '[{"Name":"Master","InstanceGroupType":"MASTER","InstanceType":"m4.xlarge","InstanceCount":1,"EbsConfiguration":{"EbsBlockDeviceConfigs":[{"VolumeSpecification":{"VolumeType":"gp3","SizeInGB":32}}]}},{"Name":"Core","InstanceGroupType":"CORE","InstanceType":"m4.xlarge","InstanceCount":1,"EbsConfiguration":{"EbsBlockDeviceConfigs":[{"VolumeSpecification":{"VolumeType":"gp3","SizeInGB":32}}]}}]' \
    --service-role e2e-pro29t-emr-service \
    --ec2-attributes "InstanceProfile=e2e-pro29t-emr-ec2,SubnetId=$emr_sub" \
    --no-auto-terminate --tags e2e-fixture=pro29t --query ClusterId)
  # Avoid emr-no-auto-termination on this cluster (moto shim in e2e-moto.sh).
  p29 emr put-auto-termination-policy --cluster-id "$emr_id" --auto-termination-policy IdleTimeout=3600 > /dev/null
  # Moto never stamps EMR system tags on the EC2 nodes; add them so Free EC2
  # checks leave the nodes to EMR (checks.go OldInstanceTypes; graviton skip).
  emr_nodes=$(p29 emr list-instances --cluster-id "$emr_id" --instance-states RUNNING \
    --query 'Instances[].Ec2InstanceId')
  for nid in $emr_nodes; do
    p29 ec2 create-tags --resources "$nid" --tags \
      "Key=aws:elasticmapreduce:job-flow-id,Value=$emr_id" \
      "Key=e2e-fixture,Value=pro29t" \
      "Key=Name,Value=e2e-pro29t-emr-node" > /dev/null
  done

  # --- ec2-sqlserver-overprovisioned (ec2_sqlserver_pro.go): running On-Demand
  # Shared/Dedicated instance with SQL Standard/Web UsageOperation and Price List
  # default vCPUs above the edition cap (Std 48 / Web 32). Silent when: no Usage;
  # !observed (ineligible lifecycle/tenancy/reservation, not running, or limit 0);
  # Current.VCPU <= limit. Unpriced when no same-family target / missing price /
  # target not cheaper (PriceIssue). PYMOTO DescribeInstances sets
  # usageOperation=RunInstances:0006 for e2e-role=sql; Price List rows for
  # m5.24xlarge + m5.12xlarge. gp3 root avoids gp2-to-gp3. No CPU series ⇒
  # EC2LooksIdle false (idle-ec2). Not LinuxOnDemand ⇒ no graviton/old-type.
  sql_vpc=$(p29 ec2 create-vpc --cidr-block 10.79.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29t-sql-vpc},{Key=e2e-fixture,Value=pro29t}]" \
    --query Vpc.VpcId)
  sql_sub=$(p29 ec2 create-subnet --vpc-id "$sql_vpc" --cidr-block 10.79.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29t-sql-sub},{Key=e2e-fixture,Value=pro29t}]" \
    --query Subnet.SubnetId)
  # Windows AMI (SQL license-included billing code is patched, not the image).
  sql_ami=$(p29 ec2 describe-images --owners amazon --query "Images[?Platform=='windows'] | [0].ImageId")
  sql_root=$(p29 ec2 describe-images --image-ids "$sql_ami" --query 'Images[0].RootDeviceName')
  sql_id=$(p29 ec2 run-instances --image-id "$sql_ami" --instance-type m5.24xlarge --count 1 \
    --block-device-mappings "[{\"DeviceName\":\"$sql_root\",\"Ebs\":{\"VolumeType\":\"gp3\",\"VolumeSize\":30,\"DeleteOnTermination\":true}}]" \
    --subnet-id "$sql_sub" --no-associate-public-ip-address \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29t-sql},{Key=e2e-fixture,Value=pro29t},{Key=e2e-role,Value=sql}]" \
    --query 'Instances[0].InstanceId')

  # --- unused-shield-advanced (shield_pro.go): global LoadShieldAdvanced.
  # Silent when: no subscription; HasProtections (unjudged); AutoRenewDisabled
  # AND End <= Now. e2e-moto.sh creates an Organization before pro29*, so
  # Standalone is false → unpriced (shield_pro.go:54-57). Moto lacks
  # UpdateSubscription and emits unparseable EndTime strings: PYMOTO shims both
  # for pro29t. Fix (disable auto-renew) does NOT clear the finding while the
  # term remains (shield_pro.go:33-35,59-62); ledger never books unpriced
  # (ledger_pro.go:168).
  p29 shield create-subscription > /dev/null
  shield_arn=$(p29 shield describe-subscription --query Subscription.SubscriptionArn)

  # No CloudWatch readers for these four checks (see comments above). Keep an
  # empty batch file so the planting step stays in the same shape as 29s.
  python3 - "$dir" <<'PY'
from pathlib import Path
import json
import sys

Path(sys.argv[1], "noop-0.json").write_text(json.dumps([]))
PY
  # Empty PutMetricData is rejected by AWS/moto; skip planting when unused.

  scan_pro29t before

  p29 cloudfront tag-resource --resource "$cf_arn" --tags "Items=[{Key=costhound-e2e,Value=partial}]" > /dev/null
  p29 emr add-tags --resource-id "$emr_id" --tags costhound-e2e=partial > /dev/null
  p29 ec2 create-tags --resources "$sql_id" --tags "$partial_tag" > /dev/null
  p29 shield tag-resource --resource-arn "$shield_arn" --tags "$partial_tag" > /dev/null
  scan_pro29t partial

  # cloudfront-dedicated-ip-ssl Fix: switch the distribution to SNI-only.
  # q/--output text cannot round-trip DistributionConfig; use JSON for this call.
  aws --region "$region" --output json cloudfront get-distribution-config --id "$cf_id" > "$dir/cf-get.json"
  cf_etag=$(python3 -c 'import json; print(json.load(open("'"$dir"'/cf-get.json"))["ETag"])')
  python3 - "$dir/cf-get.json" "$dir/cf-sni.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
cfg = doc["DistributionConfig"]
vc = cfg.get("ViewerCertificate") or {}
cfg["ViewerCertificate"] = {
    "CloudFrontDefaultCertificate": False,
    "ACMCertificateArn": vc.get("ACMCertificateArn") or vc.get("AcmCertificateArn"),
    "SSLSupportMethod": "sni-only",
    "MinimumProtocolVersion": vc.get("MinimumProtocolVersion") or "TLSv1.2_2021",
}
json.dump(cfg, open(sys.argv[2], "w"))
PY
  p29 cloudfront update-distribution --id "$cf_id" --if-match "$cf_etag" \
    --distribution-config "file://$dir/cf-sni.json" > /dev/null

  # emr-prev-gen-instances: Fix lines are advisory (describe only). Terminate so
  # the prev-gen nodes stop billing; finding resolves via default diff.
  p29 emr terminate-clusters --cluster-ids "$emr_id" > /dev/null
  for _ in {1..20}; do
    emr_state=$(p29 emr describe-cluster --cluster-id "$emr_id" --query Cluster.Status.State)
    if [[ $emr_state == TERMINATED || $emr_state == TERMINATED_WITH_ERRORS ]]; then
      break
    fi
    sleep 1
  done

  # ec2-sqlserver-overprovisioned Fix (ec2_sqlserver_pro.go): stop, change type
  # to target, start. Ledger verifies via sqlServerFixed (report/ec2_sqlserver_pro.go).
  p29 ec2 stop-instances --instance-ids "$sql_id" > /dev/null
  p29 ec2 wait instance-stopped --instance-ids "$sql_id"
  p29 ec2 modify-instance-attribute --instance-id "$sql_id" --instance-type Value=m5.12xlarge > /dev/null
  p29 ec2 start-instances --instance-ids "$sql_id" > /dev/null
  p29 ec2 wait instance-running --instance-ids "$sql_id"

  # unused-shield-advanced Fix: disable auto-renew (moto UpdateSubscription shim).
  p29 shield update-subscription --auto-renew DISABLED > /dev/null

  scan_pro29t fixed

  python3 - "$dir" "$region" "$cf_cert" "$cf_id" "$cf_arn" "$emr_id" "$emr_name" \
    "$sql_id" "$shield_arn" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    output, region, cf_cert, cf_id, cf_arn, emr_id, emr_name, sql_id, shield_arn,
) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# cloudfront-dedicated-ip-ssl: built-in constant (cloudfront_pro.go:20).
CF_MONTH = 600.0
# emr-prev-gen: Price List empty for m4/m6a → built-in ec2_table.go
# m4.xlarge=0.2, cheapest twin m6a.xlarge=0.1728 (EMRCurrentOptions + sort).
EMR_OLD, EMR_NEW = 0.2, 0.1728
EMR_NODES = 2
EMR_MONTH = (EMR_OLD - EMR_NEW) * HOURS * EMR_NODES
# SQL Standard license-included rows served by PYMOTO (live us-east-1 list, checked 2026-11-30).
SQL_CUR_HOUR, SQL_TGT_HOUR = 20.544, 10.272
SQL_MONTH = (SQL_CUR_HOUR - SQL_TGT_HOUR) * HOURS


def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} skipped={run.get('skipped')} "
        f"parked={run.get('parked')} unjudged={run.get('unjudged')}"
    )


def matches(run, check, key):
    return [
        f for f in (run.get("findings") or [])
        if f["check"] == check and (f.get("key") or f["resource"]) == key
    ]


def one(run, check, key):
    got = matches(run, check, key)
    if len(got) != 1:
        fail(f"expected one {check} for {key!r}, got {len(got)}", run)
    return got[0]


for run in (before, partial, fixed):
    if run.get("plan") != "team" or run.get("regions") != [region] or not run.get("account"):
        fail(f"plan/regions/account: {run.get('plan')} {run.get('regions')} {run.get('account')}", run)

# Priced checks that clear on fix.
priced = {
    "cloudfront-dedicated-ip-ssl": (cf_cert, CF_MONTH, {
        "certificate_id": cf_cert, "distribution_ids": cf_id,
    }),
    "emr-prev-gen-instances": (emr_id, EMR_MONTH, {
        "cluster": emr_id, "name": emr_name,
    }),
    "ec2-sqlserver-overprovisioned": (sql_id, SQL_MONTH, {
        "instance": sql_id, "type": "m5.24xlarge", "edition": "Standard",
        "vcpu": "96", "usage_operation": "RunInstances:0006",
        "target_type": "m5.12xlarge", "target_vcpu": "48",
    }),
}

originals = {}
resolved = (fixed.get("diff") or {}).get("resolved") or []
for check, (key, amount, facts) in priced.items():
    orig = one(before, check, key)
    originals[orig["id"]] = orig
    again = one(partial, check, key)
    for run, finding in ((before, orig), (partial, again)):
        if not finding.get("priced") or not math.isclose(finding.get("monthly_usd", 0), amount, abs_tol=0.01):
            fail(f"{check} amount want {amount:.2f}, got {finding.get('monthly_usd')}", run)
        for name, value in facts.items():
            got = (finding.get("facts") or {}).get(name)
            if got != value:
                fail(f"{check} fact {name} want {value!r}, got {got!r}", run)
    if (again["id"], again["monthly_usd"]) != (orig["id"], orig["monthly_usd"]):
        fail(f"{check}: retagging changed the finding ID or amount", partial)
    if matches(fixed, check, key):
        fail(f"{check}: finding survived its fix", fixed)
    rows = [f for f in resolved if f.get("id") == orig["id"]]
    if len(rows) != 1 or rows[0].get("monthly_usd") != orig["monthly_usd"]:
        fail(f"{check}: expected exactly one matching diff.resolved entry, got {rows}", fixed)

# unused-shield-advanced: org exists ⇒ !Standalone ⇒ unpriced (shield_pro.go:54-57).
# After update-subscription DISABLED the finding remains while End is still in
# the future (shield_pro.go:33-35,59-62); default diff does not resolve it;
# ledger skips unpriced (ledger_pro.go:168).
shield_key = "shield-advanced-subscription"
shield_before = one(before, "unused-shield-advanced", shield_key)
shield_partial = one(partial, "unused-shield-advanced", shield_key)
if shield_before.get("priced") or shield_before.get("monthly_usd"):
    fail(f"unused-shield-advanced must be unpriced with an Organization: {shield_before}", before)
if (shield_partial["id"], shield_partial.get("monthly_usd")) != (
    shield_before["id"], shield_before.get("monthly_usd")
):
    fail("unused-shield-advanced: retagging changed the finding", partial)
shield_fixed = one(fixed, "unused-shield-advanced", shield_key)
if (shield_fixed.get("facts") or {}).get("auto_renew") != "DISABLED":
    fail(f"unused-shield-advanced after fix want auto_renew DISABLED, got {shield_fixed}", fixed)
if any(f.get("id") == shield_before["id"] for f in resolved):
    fail("unused-shield-advanced must not appear in diff.resolved after disable-only fix", fixed)

if len(originals) != len(priced):
    fail("before: fixture finding IDs must be distinct", before)

fixture_refs = (cf_cert, cf_id, emr_id, emr_name, sql_id, shield_arn, shield_key)
allowed_extra = set()  # EMR tags + gp3 + auto-term should keep extras off the fixture
for run, expected in (
    (before, set(originals) | {shield_before["id"]}),
    (partial, set(originals) | {shield_before["id"]}),
    (fixed, {shield_fixed["id"]}),
):
    for f in run.get("findings") or []:
        labels = (f.get("key", ""), f["resource"], *(f.get("facts") or {}).values())
        if f["id"] not in expected and f["id"] not in allowed_extra and any(
            ref and ref in label for ref in fixture_refs for label in labels
        ):
            fail(f"unexpected fixture finding {f['check']} for {f['resource']}", run)

if (partial.get("ledger") or {}).get("this_run_fixes", 0) != 0:
    fail("partial: retagging must not book savings", partial)
# Only the three priced, cleared findings book.
if (fixed.get("ledger") or {}).get("this_run_fixes", 0) != len(priced):
    fail(f"fixed: ledger must book {len(priced)} priced fixes (shield stays unpriced)", fixed)

ledger_path = output / "history" / before["account"] / "ledger.json"
try:
    entries = json.loads(ledger_path.read_text())
except (OSError, ValueError) as exc:
    fail(f"could not read ledger: {exc}", fixed)
for finding_id, orig in originals.items():
    booked = [e for e in entries if e.get("id") == finding_id]
    fields = ("check", "resource", "monthly_usd")
    if len(booked) != 1 or any(booked[0].get(field) != orig[field] for field in fields):
        fail(f"{orig['check']}: expected one matching ledger entry, got {booked}", fixed)
if any(e.get("id") == shield_before["id"] for e in entries):
    fail("ledger must not book unpriced unused-shield-advanced", fixed)

print(
    "E2E PASS (pro 11-29t): cloudfront-dedicated-ip-ssl, emr-prev-gen-instances, "
    "ec2-sqlserver-overprovisioned, unused-shield-advanced"
)
PY
)
