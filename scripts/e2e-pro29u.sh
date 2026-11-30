# Sourced by e2e-moto.sh after e2e-pro29s.sh. Checks: data-transfer-spend,
# eks-extended-support, log-ingest.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29u.XXXXXX)
  p29() { q --region "$region" "$@"; }
  # Enable the global Cost Explorer usage and commitment reads for this part.
  # They would be billed per request on AWS. The parent points every call at moto.
  scan_pro29u() {
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 14 \
      -min-usd 0 -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29u'
  partial_tag=costhound-e2e=partial

  fixture_role() {
    p29 iam create-role --role-name "e2e-pro29u-$1" --tags "$tag" \
      --assume-role-policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"Service\":\"$2\"},\"Action\":\"sts:AssumeRole\"}]}" \
      --query Role.Arn
  }

  # --- data-transfer-spend: needs a successful global CE read attached to
  # Usage, groups with usage type + service keys, a recognized transfer kind,
  # and >=$25 of unblended Usage cost per kind and billed region. A non-GB
  # quantity only hides the GB fact. No resource tag/age/state/metric gate.
  # Populate a synthetic S3 inter-region charge while replication is enabled.
  # Both empty buckets have lifecycle rules to avoid S3 MPU/version findings.
  source_bucket=e2e-pro29u-transfer-source
  replica_bucket=e2e-pro29u-transfer-replica
  replica_region=us-east-2
  replica_role=$(fixture_role s3-replication s3.amazonaws.com)
  p29 s3api create-bucket --bucket "$source_bucket" > /dev/null
  q --region "$replica_region" s3api create-bucket --bucket "$replica_bucket" \
    --create-bucket-configuration "LocationConstraint=$replica_region" > /dev/null
  bucket_tags='TagSet=[{Key=e2e-fixture,Value=pro29u}]'
  lifecycle='{"Rules":[{"ID":"e2e-pro29u-cleanup","Status":"Enabled","Filter":{},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":7},"NoncurrentVersionExpiration":{"NoncurrentDays":30}}]}'
  for bucket in "$source_bucket" "$replica_bucket"; do
    bucket_region=$region
    if [[ $bucket == "$replica_bucket" ]]; then
      bucket_region=$replica_region
    fi
    q --region "$bucket_region" s3api put-bucket-tagging --bucket "$bucket" --tagging "$bucket_tags" > /dev/null
    q --region "$bucket_region" s3api put-bucket-versioning --bucket "$bucket" \
      --versioning-configuration Status=Enabled > /dev/null
    q --region "$bucket_region" s3api put-bucket-lifecycle-configuration --bucket "$bucket" \
      --lifecycle-configuration "$lifecycle" > /dev/null
  done
  replica_arn="arn:aws:s3:::$replica_bucket"
  p29 s3api put-bucket-replication --bucket "$source_bucket" \
    --replication-configuration "{\"Role\":\"$replica_role\",\"Rules\":[{\"ID\":\"e2e-pro29u-cross-region\",\"Status\":\"Enabled\",\"Prefix\":\"\",\"Destination\":{\"Bucket\":\"$replica_arn\"}}]}" > /dev/null

  # --- eks-extended-support: needs Usage, readable List/DescribeCluster and
  # a matching DescribeClusterVersions status of extended-support. A STANDARD
  # upgrade policy suppresses it. EndOfStandard is optional evidence, and no
  # tag, age, status, node count or CloudWatch metric gates the finding. Moto
  # omits the policy (which the check accepts). One Fargate profile prevents
  # empty-eks-cluster, with no managed nodes or workload metrics to rightsize.
  eks_name=e2e-pro29u-eks
  eks_profile=e2e-pro29u-fargate
  eks_role=$(fixture_role eks-control-plane eks.amazonaws.com)
  pod_role=$(fixture_role eks-pods eks-fargate-pods.amazonaws.com)
  eks_vpc=$(p29 ec2 create-vpc --cidr-block 10.82.0.0/16 \
    --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29u-vpc},{Key=e2e-fixture,Value=pro29u}]' \
    --query Vpc.VpcId)
  eks_sub_a=$(p29 ec2 create-subnet --vpc-id "$eks_vpc" --cidr-block 10.82.1.0/24 --availability-zone "${region}a" \
    --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29u-sub-a},{Key=e2e-fixture,Value=pro29u}]' \
    --query Subnet.SubnetId)
  eks_sub_b=$(p29 ec2 create-subnet --vpc-id "$eks_vpc" --cidr-block 10.82.2.0/24 --availability-zone "${region}b" \
    --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29u-sub-b},{Key=e2e-fixture,Value=pro29u}]' \
    --query Subnet.SubnetId)
  eks_arn=$(p29 eks create-cluster --name "$eks_name" --role-arn "$eks_role" --kubernetes-version 1.33 \
    --resources-vpc-config "subnetIds=$eks_sub_a,$eks_sub_b" --no-bootstrap-self-managed-addons \
    --tags e2e-fixture=pro29u --query cluster.arn)
  p29 eks create-fargate-profile --cluster-name "$eks_name" --fargate-profile-name "$eks_profile" \
    --pod-execution-role-arn "$pod_role" --subnets "$eks_sub_a" "$eks_sub_b" \
    --selectors '[{"namespace":"e2e-pro29u"}]' --tags e2e-fixture=pro29u > /dev/null

  # --- log-ingest: requires Usage and positive usage-days, a listed group
  # with a readable IncomingBytes sum, Standard or omitted class, and >=10
  # GiB/month extrapolated at the default threshold. No age, tag, stored-byte
  # or retention gate. No flow log destination, so vended-tier/duplicate
  # rules do not apply. Set retention to keep log-retention out of this case.
  # This group's volume is too low for the self-hosted Loki option on its own.
  log_group=e2e-pro29u-ingest
  ia_group="${log_group}-ia"
  sender=e2e-pro29u-sender
  create_log_group() {
    p29 logs create-log-group --log-group-name "$1" --log-group-class "$2" --tags e2e-fixture=pro29u > /dev/null
    p29 logs put-retention-policy --log-group-name "$1" --retention-in-days 14 > /dev/null
  }
  create_log_group "$log_group" STANDARD

  python3 - "$dir" "$log_group" "$ia_group" <<'PY'
# Logs (LoadUsage -> statMetrics, usage.go:179,259,503,547) reads
# [now - 14*24h, now), period 86400, Sum. Put one point per group at now-7d.
# Cost Explorer (costexplorer_transfer_pro.go:121,160) reads 30 whole UTC
# days ending yesterday at 00:00 UTC exclusive, MONTHLY aggregation, no CW.
# EKS joins the current cluster version/policy to its status and support
# dates from DescribeClusterVersions; it has no metric window.
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

output, log_group, ia_group = sys.argv[1:]
now = datetime.now(timezone.utc)
for name, group in (("logs", log_group), ("logs-ia", ia_group)):
    point = {
        "MetricName": "IncomingBytes",
        "Value": 14 * (1 << 30),
        "Unit": "Bytes",
        "Timestamp": (now - timedelta(days=7)).isoformat(),
        "Dimensions": [{"Name": "LogGroupName", "Value": group}],
    }
    Path(output, f"{name}-0.json").write_text(json.dumps([point]))
Path(output, "event.json").write_text(json.dumps([
    {"timestamp": int(now.timestamp() * 1000), "message": "e2e-pro29u sender sample"},
]))
PY

  # Streams have no tag API. Use the same named CLI sender for the cutover.
  send_sample() {
    p29 logs create-log-stream --log-group-name "$1" --log-stream-name "$sender" > /dev/null
    p29 logs put-log-events --log-group-name "$1" --log-stream-name "$sender" \
      --log-events "file://$dir/event.json" > /dev/null
  }
  send_sample "$log_group"
  p29 cloudwatch put-metric-data --namespace AWS/Logs --metric-data "file://$dir/logs-0.json" > /dev/null

  scan_pro29u before

  p29 s3api put-bucket-tagging --bucket "$source_bucket" \
    --tagging 'TagSet=[{Key=e2e-fixture,Value=pro29u},{Key=costhound-e2e,Value=partial}]' > /dev/null
  p29 eks tag-resource --resource-arn "$eks_arn" --tags "$partial_tag" > /dev/null
  p29 logs tag-log-group --log-group-name "$log_group" --tags "$partial_tag" > /dev/null
  scan_pro29u partial

  # data-transfer-spend Fix (inter-region): check replication, then read
  # locally and stop the unused remote copy. Buckets are empty. Deleting the
  # replication rule changes the synthetic CE bill for the next scan.
  replica_before=$(p29 s3api get-bucket-replication --bucket "$source_bucket" \
    --query 'ReplicationConfiguration.Rules[0].Destination.Bucket')
  p29 s3api delete-bucket-replication --bucket "$source_bucket" > /dev/null

  # eks-extended-support Fix: check add-ons and node groups, then upgrade one
  # minor version. This fixture provisions no add-ons; moto lacks ListAddons.
  eks_nodes=$(p29 eks list-nodegroups --cluster-name "$eks_name" --query 'length(nodegroups)')
  upgrade_status=$(p29 eks update-cluster-version --name "$eks_name" --kubernetes-version 1.34 --query update.status)
  upgraded_version=$(p29 eks describe-cluster --name "$eks_name" --query cluster.version)

  # log-ingest Fix: create an IA group, then point the sender at it. Plant the
  # same ingest there to prove the class gate. Retire the old fixture group
  # after the cutover since its historical metric would stay in the window.
  create_log_group "$ia_group" INFREQUENT_ACCESS
  send_sample "$ia_group"
  p29 cloudwatch put-metric-data --namespace AWS/Logs --metric-data "file://$dir/logs-ia-0.json" > /dev/null
  p29 logs delete-log-group --log-group-name "$log_group" > /dev/null
  ia_class=$(p29 logs describe-log-groups --log-group-name-prefix "$ia_group" --query 'logGroups[0].logGroupClass')

  scan_pro29u fixed

  python3 - "$dir" "$region" "$source_bucket" "$replica_arn" "$replica_before" "$replica_region" \
    "$eks_name" "$eks_profile" "$eks_vpc" "$eks_sub_a" "$eks_sub_b" "$eks_nodes" "$upgrade_status" \
    "$upgraded_version" "$log_group" "$ia_group" "$ia_class" <<'PY'
from datetime import datetime, timedelta, timezone
import json
import math
from pathlib import Path
import sys

(
    output, region, source_bucket, replica_arn, replica_before, replica_region,
    eks_name, eks_profile, eks_vpc, eks_sub_a, eks_sub_b, eks_nodes, upgrade_status,
    upgraded_version, log_group, ia_group, ia_class,
) = sys.argv[1:]
output = Path(output)


def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} skipped={run.get('skipped')} "
        f"parked={run.get('parked')} unjudged={run.get('unjudged')}"
    )


def load_scan(name):
    try:
        return json.loads((output / f"{name}.json").read_text())
    except (OSError, ValueError) as exc:
        fail(f"could not read {name} scan at {output}: {exc}", {})


def matches(run, check, resource):
    return [
        f for f in (run.get("findings") or [])
        if f["check"] == check and f["region"] == region and (f.get("key") or f["resource"]) == resource
    ]


def one(run, check, resource):
    got = matches(run, check, resource)
    if len(got) != 1:
        fail(f"expected one {check} for {resource!r}, got {len(got)}", run)
    return got[0]


before, partial, fixed = (load_scan(name) for name in ("before", "partial", "fixed"))
for run in (before, partial, fixed):
    if (run.get("plan") != "team" or run.get("regions") != [region]
            or not run.get("account") or run.get("account") != before.get("account")):
        fail(f"plan/regions/account: {run.get('plan')} {run.get('regions')} {run.get('account')}", run)
    calls = (run.get("run") or {}).get("calls") or []
    for op in ("GetCostAndUsage", "ListClusters", "DescribeCluster", "DescribeClusterVersions", "DescribeLogGroups", "GetMetricData"):
        reads = [c for c in calls if c["operation"] == op and c["region"] == region]
        if not any(c["outcome"] == "ok" for c in reads):
            fail(f"expected successful {op} through the read-only guard, got {reads}", run)
    for call in calls:
        if call["outcome"] == "refused" or not call["operation"].startswith(
            ("Describe", "List", "Get", "Head", "BatchGet", "Lookup", "Search")
        ):
            fail(f"unexpected AWS call from scan: {call}", run)

if (replica_before != replica_arn or eks_nodes != "0" or upgrade_status != "Successful"
        or upgraded_version != "1.34" or ia_class != "INFREQUENT_ACCESS"):
    fail(f"fixture fix state: replication={replica_before!r}, node groups={eks_nodes!r}, "
         f"upgrade={upgrade_status!r}/{upgraded_version!r}, log class={ia_class!r}", fixed)

# EKS uses a constant surcharge. The Price List returns no AmazonCloudWatch
# Data Payload rows (DataProcessing-Bytes / DataProcessingIA-Bytes); Logs uses
# the defaults. All three rates come from internal/pricing/pricing.go:72–78.
monthly_gib = (14 * (1 << 30)) / (1 << 30) / 14 * 30.4
logs_standard, logs_ia = 0.50, 0.25
priced = {
    "eks-extended-support": (
        eks_name, (0.60 - 0.10) * 730, "high", "Kubernetes 1.33 has been in extended support since ",
        f"aws eks update-cluster-version --region {region} --name {eks_name} --kubernetes-version 1.34",
    ),
    "log-ingest": (
        log_group, monthly_gib * (logs_standard - logs_ia), "medium",
        f"ingests about {monthly_gib:.0f} GB a month (${monthly_gib * logs_standard:.2f} a month) at the Standard class",
        f"aws logs create-log-group --region {region} --log-group-name {ia_group} --log-group-class INFREQUENT_ACCESS",
    ),
}
transfer = "data-transfer-spend"
transfer_ref = "data-transfer:inter-region"
transfer_facts = {
    "type": "inter-region", "region": region, "usd_30d": "40.00", "gb_30d": "400.0",
    "services": "Amazon Simple Storage Service", "covered_usd": "0.00",
}
orig_transfer = one(before, transfer, transfer_ref)
for run in (before, partial):
    finding = one(run, transfer, transfer_ref)
    # transferFinding (internal/checks/data_transfer_spend_pro.go:130) emits
    # billed cost with Priced=false. PricingMode is PriceCostOnly (pricing.go:30).
    if finding.get("priced") or finding.get("monthly_usd") != 0 or finding.get("confidence") != "medium":
        fail(f"{transfer}: expected cost-only advice, got {finding}", run)
    if finding.get("id") != orig_transfer.get("id") or not finding.get("id"):
        fail(f"{transfer}: retagging changed the finding ID", run)
    for name, value in transfer_facts.items():
        if (finding.get("facts") or {}).get(name) != value:
            fail(f"{transfer}: expected fact {name}={value!r}", run)
    detail = finding["detail"]
    if ("$40.00 billed over 30 days" not in detail or "40.0% of the account's on-demand usage cost" not in detail
            or f"Sent to: {replica_region} $40.00" not in detail):
        fail(f"{transfer}: unexpected billed-cost detail {detail!r}", run)
    end = datetime.fromisoformat(run["scanned_at"]).astimezone(timezone.utc).date() - timedelta(days=1)
    start = end - timedelta(days=30)
    if not any(f"GetCostAndUsage {start} to {end} (end exclusive" in e for e in finding.get("evidence", [])):
        fail(f"{transfer}: expected a 30-day window from {start} to {end}", run)

originals = {}
resolved = (fixed.get("diff") or {}).get("resolved") or []
for check, (resource, amount, confidence, detail, fix) in priced.items():
    orig = one(before, check, resource)
    again = one(partial, check, resource)
    for run, finding in ((before, orig), (partial, again)):
        if not finding.get("priced") or not math.isclose(finding.get("monthly_usd", 0), amount, abs_tol=0.01):
            fail(f"{check}: expected ${amount:.2f}/mo, got {finding.get('monthly_usd')}", run)
        if finding.get("confidence") != confidence or detail not in finding["detail"] or fix not in finding.get("fix", []):
            fail(f"{check}: unexpected evidence or CLI fix", run)
    if not orig.get("id") or (again["id"], again["monthly_usd"]) != (orig["id"], orig["monthly_usd"]):
        fail(f"{check}: retagging changed the finding ID or amount", partial)
    originals[orig["id"]] = orig
    if matches(fixed, check, resource):
        fail(f"{check}: finding survived its fix", fixed)
    rows = [f for f in resolved if f.get("id") == orig["id"]]
    if len(rows) != 1 or rows[0].get("monthly_usd") != orig["monthly_usd"]:
        fail(f"{check}: expected one matching diff.resolved entry, got {rows}", fixed)

# Billed transfer can dip below the threshold without a fix. Compare omits
# it from diff (internal/report/diff_pro.go:52). The priced/positive requirement
# also excludes it from the ledger (internal/report/ledger_pro.go:168).
if matches(fixed, transfer, transfer_ref) or any(f.get("check") == transfer for f in resolved):
    fail(f"{transfer}: the bill cleared and must be absent from findings and diff.resolved", fixed)
if len({*originals, orig_transfer["id"]}) != 3:
    fail("before: fixture finding IDs must be distinct", before)

fixture_refs = (source_bucket, replica_arn.removeprefix("arn:aws:s3:::"), eks_name, eks_profile,
                eks_vpc, eks_sub_a, eks_sub_b, log_group, ia_group)
for run, expected in ((before, originals), (partial, originals), (fixed, {})):
    for finding in run.get("findings") or []:
        labels = (finding.get("key", ""), finding["resource"], *(finding.get("facts") or {}).values())
        if finding["id"] not in expected and any(ref in label for ref in fixture_refs for label in labels):
            fail(f"unexpected fixture finding {finding['check']} for {finding['resource']}", run)

if (partial.get("ledger") or {}).get("this_run_fixes", 0) != 0:
    fail("partial: retagging must not book savings", partial)
if (fixed.get("ledger") or {}).get("this_run_fixes", 0) != len(priced):
    fail(f"fixed: expected {len(priced)} priced fixes", fixed)

# The readable-disappearance diff rule (internal/report/diff_pro.go:226)
# keeps the previous finding and the ledger books its last seen amount once.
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
if any(e.get("check") == transfer or e.get("id") == orig_transfer["id"] for e in entries):
    fail(f"{transfer}: billed transfer must never book savings", fixed)

print("E2E PASS (pro 11-29u): data-transfer-spend, eks-extended-support, log-ingest")
PY
)
