# Sourced by e2e-moto.sh. Checks: idle-apprunner-service, idle-mwaa,
# idle-docdb-elastic, idle-appstream-fleet.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29v.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29v() {
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 14 \
      -min-usd 0 -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29v'
  partial_tag=costhound-e2e=partial

  # --- idle-apprunner-service: requires Usage, a complete ListServices read
  # and RUNNING state, ARN, ID and name. CPUUtilization must cover every
  # full UTC day with the exact dimensions. Requests must read complete
  # and zero, with no alternate series or listed yet empty activity series.
  # DescribeService must still show RUNNING, memory in (0,12] GB and a
  # scaling ARN with positive MinSize for pricing. No tag or age gate.
  app_name=e2e-pro29v-runner
  scaling_arn=$(p29 apprunner create-auto-scaling-configuration --auto-scaling-configuration-name e2e-pro29v-scaling \
    --min-size 2 --max-size 4 --tags "$tag" --query AutoScalingConfiguration.AutoScalingConfigurationArn)
  app_arn=$(p29 apprunner create-service --service-name "$app_name" --auto-scaling-configuration-arn "$scaling_arn" \
    --instance-configuration Cpu=1024,Memory=2048 --tags "$tag" \
    --source-configuration '{"ImageRepository":{"ImageIdentifier":"public.ecr.aws/nginx/nginx:latest","ImageRepositoryType":"ECR_PUBLIC","ImageConfiguration":{"Port":"80"}},"AutoDeploymentsEnabled":false}' \
    --query Service.ServiceArn)
  app_id=$(p29 apprunner describe-service --service-arn "$app_arn" --query Service.ServiceId)

  # --- idle-mwaa: requires Usage, readable List/GetEnvironment, AVAILABLE
  # and CreatedAt <= the window start when present. Needs a listed heartbeat
  # with daily coverage, nonempty RunningTasks and QueuedTasks series with
  # every series covering every day at zero, successful task-metric reads
  # and no positive TaskInstanceSuccesses/Failures. No tag or scheduler-count
  # gate. Pricing needs one environment-hour rate for the class.
  # Own private subnets and SG have no NAT, endpoints or public interfaces.
  # The empty versioned bucket has lifecycle rules for MPU and old versions.
  # The three AmazonMWAA series stay below the custom-metrics threshold
  # even when moto lists each point of a multidimensional series separately.
  vpc=$(p29 ec2 create-vpc --cidr-block 10.86.0.0/16 \
    --tag-specifications 'ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29v-vpc},{Key=e2e-fixture,Value=pro29v}]' \
    --query Vpc.VpcId)
  sub_a=$(p29 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.86.1.0/24 --availability-zone "${region}a" \
    --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29v-sub-a},{Key=e2e-fixture,Value=pro29v}]' \
    --query Subnet.SubnetId)
  sub_b=$(p29 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.86.2.0/24 --availability-zone "${region}b" \
    --tag-specifications 'ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29v-sub-b},{Key=e2e-fixture,Value=pro29v}]' \
    --query Subnet.SubnetId)
  sg=$(p29 ec2 create-security-group --vpc-id "$vpc" --group-name e2e-pro29v-sg --description 'Pro 29v fixture' \
    --tag-specifications 'ResourceType=security-group,Tags=[{Key=Name,Value=e2e-pro29v-sg},{Key=e2e-fixture,Value=pro29v}]' \
    --query GroupId)
  p29 ec2 authorize-security-group-ingress --group-id "$sg" \
    --ip-permissions "[{\"IpProtocol\":\"-1\",\"UserIdGroupPairs\":[{\"GroupId\":\"$sg\"}]}]" \
    --tag-specifications 'ResourceType=security-group-rule,Tags=[{Key=Name,Value=e2e-pro29v-self},{Key=e2e-fixture,Value=pro29v}]' > /dev/null
  mwaa_bucket=e2e-pro29v-airflow-source
  p29 s3api create-bucket --bucket "$mwaa_bucket" > /dev/null
  p29 s3api put-bucket-tagging --bucket "$mwaa_bucket" --tagging 'TagSet=[{Key=e2e-fixture,Value=pro29v}]' > /dev/null
  p29 s3api put-bucket-versioning --bucket "$mwaa_bucket" --versioning-configuration Status=Enabled > /dev/null
  p29 s3api put-bucket-lifecycle-configuration --bucket "$mwaa_bucket" \
    --lifecycle-configuration '{"Rules":[{"ID":"e2e-pro29v-cleanup","Status":"Enabled","Filter":{},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":7},"NoncurrentVersionExpiration":{"NoncurrentDays":30}}]}' > /dev/null
  mwaa_role=$(p29 iam create-role --role-name e2e-pro29v-airflow-role --tags "$tag" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":["airflow.amazonaws.com","airflow-env.amazonaws.com"]},"Action":"sts:AssumeRole"}]}' \
    --query Role.Arn)
  mwaa_name=e2e-pro29v-airflow
  mwaa_arn=$(p29 mwaa create-environment --name "$mwaa_name" --environment-class mw1.small --schedulers 2 \
    --execution-role-arn "$mwaa_role" --source-bucket-arn "arn:aws:s3:::$mwaa_bucket" --dag-s3-path dags/ \
    --network-configuration "SubnetIds=$sub_a,$sub_b,SecurityGroupIds=$sg" --tags e2e-fixture=pro29v --query Arn)

  # --- idle-docdb-elastic: requires Usage, CW, complete ListClusters and
  # GetCluster, ACTIVE on both, ARN with a cluster ID and a name. Exact
  # VolumeBytesUsed identity must cover each full UTC day. Connections,
  # customer CRUD/getMore counters and document counts must read complete
  # and zero without alternate dimensions or listed but empty series
  # (including shard series). No tag or age gate. Pricing needs positive
  # shard count, nodes per shard, vCPUs per node and both list rates.
  # The optional recent storage read adds storage to the compute estimate.
  doc_name=e2e-pro29v-elastic
  doc_arn=$(p29 docdb-elastic create-cluster --cluster-name "$doc_name" --auth-type PLAIN_TEXT \
    --admin-user-name fixtureadmin --admin-user-password 'Fixture-Only-29v!' \
    --shard-count 1 --shard-instance-count 2 --shard-capacity 2 --subnet-ids "$sub_a" "$sub_b" \
    --vpc-security-group-ids "$sg" --tags e2e-fixture=pro29v --query cluster.clusterArn)
  doc_id=${doc_arn##*/}

  # --- idle-appstream-fleet: requires Usage, a complete DescribeFleets and
  # CW read, name and ARN, RUNNING Always-On or On-Demand fleet with positive
  # Running or Available capacity respectively, and a nonzero CreatedTime <=
  # window start. InUse, ActiveUserSessions and DrainModeActiveUserSessions
  # must be zero. InUseCapacity (ActiveUserSessionCapacity for multi-session)
  # needs complete coverage at zero. Multi-session drain use must also read
  # zero when present. This is a single-session On-Demand fleet, with zero
  # InUseCapacity and a positive ActualCapacity average for pricing. No tag gate.
  fleet_name=e2e-pro29v-fleet
  fleet_class=stream.standard.medium
  fleet_arn=$(p29 appstream create-fleet --name "$fleet_name" --instance-type "$fleet_class" --fleet-type ON_DEMAND \
    --image-name AppStream-WinServer2019-12-19-2022 --compute-capacity DesiredInstances=3 \
    --tags e2e-fixture=pro29v --query Fleet.Arn)
  p29 appstream start-fleet --name "$fleet_name" > /dev/null

  python3 - "$dir" "$app_name" "$app_id" "$mwaa_name" "$doc_name" "$doc_id" "$fleet_name" <<'PY'
# All periods are 86400 seconds.
# App Runner (apprunner_pro.go -> readServiceActivity): 14 full UTC days
# plus today so far. CPUUtilization Maximum establishes coverage. Requests
# Sum has no data or listed series.
# MWAA (round_p_pro.go -> loadMWAAMetrics): 14 full UTC days ending at
# today's midnight. SchedulerHeartbeat, RunningTasks and QueuedTasks use
# Maximum. TaskInstanceSuccesses/Failures use Sum when listed. Leave absent.
# DocDB Elastic (docdb_elastic_pro.go -> readServiceActivity): 14 full UTC
# days plus today so far. VolumeBytesUsed Maximum establishes coverage and
# prices storage in a second query from yesterday's UTC midnight to now.
# DatabaseConnections Maximum and counters/documents Sum are absent.
# AppStream (appstream_pro.go): 14 full UTC days plus today so far, with an
# hour of grace for today's datapoint. InUseCapacity Maximum needs explicit
# zeros. ActualCapacity Average needs coverage and positive capacity.
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import sys

output, app_name, app_id, mwaa_name, doc_name, doc_id, fleet_name = sys.argv[1:]
now = datetime.now(timezone.utc)
today = now.replace(hour=0, minute=0, second=0, microsecond=0)
# Use midday on full days. For today's partial bucket use a point two
# hours before planting if possible, or the inclusive midnight boundary.
# This extra point also covers yesterday if the scans cross midnight.
stamps = [today - timedelta(days=age) + timedelta(hours=12) for age in range(14, 0, -1)]
stamps.append(max(today, now - timedelta(hours=2)))


def batch(name, dimensions, metrics):
    points = [
        {"MetricName": metric, "Value": value, "Unit": unit, "Timestamp": stamp.isoformat(),
         "Dimensions": [{"Name": dim, "Value": label} for dim, label in dimensions.items()]}
        for stamp in stamps for metric, value, unit in metrics
    ]
    Path(output, f"{name}.json").write_text(json.dumps(points))


batch("runner", {"ServiceID": app_id, "ServiceName": app_name}, [("CPUUtilization", 1, "Percent")])
batch("mwaa", {"Environment": mwaa_name, "Function": "Scheduler"},
      [("SchedulerHeartbeat", 1, "Count"), ("RunningTasks", 0, "Count"), ("QueuedTasks", 0, "Count")])
batch("docdb", {"ClusterId": doc_id, "ClusterName": doc_name}, [("VolumeBytesUsed", 10 * (1 << 30), "Bytes")])
batch("fleet", {"Fleet": fleet_name}, [("InUseCapacity", 0, "Count"), ("ActualCapacity", 2, "Count")])
PY
  p29 cloudwatch put-metric-data --namespace AWS/AppRunner --metric-data "file://$dir/runner.json" > /dev/null
  p29 cloudwatch put-metric-data --namespace AmazonMWAA --metric-data "file://$dir/mwaa.json" > /dev/null
  p29 cloudwatch put-metric-data --namespace AWS/DocDB-Elastic --metric-data "file://$dir/docdb.json" > /dev/null
  p29 cloudwatch put-metric-data --namespace AWS/AppStream --metric-data "file://$dir/fleet.json" > /dev/null

  scan_pro29v before

  p29 apprunner tag-resource --resource-arn "$app_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 mwaa tag-resource --resource-arn "$mwaa_arn" --tags "$partial_tag" > /dev/null
  p29 docdb-elastic tag-resource --resource-arn "$doc_arn" --tags "$partial_tag" > /dev/null
  p29 appstream tag-resource --resource-arn "$fleet_arn" --tags "$partial_tag" > /dev/null
  app_tag=$(p29 apprunner list-tags-for-resource --resource-arn "$app_arn" --query 'Tags[?Key==`costhound-e2e`].Value | [0]')
  mwaa_tag=$(p29 mwaa list-tags-for-resource --resource-arn "$mwaa_arn" --query 'Tags."costhound-e2e"')
  doc_tag=$(p29 docdb-elastic list-tags-for-resource --resource-arn "$doc_arn" --query 'tags."costhound-e2e"')
  fleet_tag=$(p29 appstream list-tags-for-resource --resource-arn "$fleet_arn" --query 'Tags."costhound-e2e"')
  scan_pro29v partial
  partial_ledger="$dir/history/$(cut -d: -f5 <<< "$app_arn")/ledger.json"
  if [[ -f $partial_ledger ]]; then
    cp "$partial_ledger" "$dir/partial-ledger.json"
  fi

  # App Runner: pause the service. Permanent deletion is optional.
  p29 apprunner pause-service --service-arn "$app_arn" > /dev/null
  app_state=$(p29 apprunner describe-service --service-arn "$app_arn" --query Service.Status)
  # MWAA: delete the environment and retain the source bucket.
  p29 mwaa delete-environment --name "$mwaa_name" > /dev/null
  mwaa_left=$(p29 mwaa list-environments --query "length(Environments[?@=='$mwaa_name'])")
  p29 s3api head-bucket --bucket "$mwaa_bucket" > /dev/null
  # DocumentDB Elastic: take and verify the manual snapshot, then delete.
  snapshot=$(p29 docdb-elastic create-cluster-snapshot --cluster-arn "$doc_arn" \
    --snapshot-name e2e-pro29v-backup --tags e2e-fixture=pro29v --query snapshot.snapshotArn)
  snapshot_state=$(p29 docdb-elastic get-cluster-snapshot --snapshot-arn "$snapshot" --query snapshot.status)
  if [[ $snapshot_state == ACTIVE ]]; then
    p29 docdb-elastic delete-cluster --cluster-arn "$doc_arn" > /dev/null
  fi
  doc_left=$(p29 docdb-elastic list-clusters --query "length(clusters[?clusterArn=='$doc_arn'])")
  # AppStream: this fixture has no associated stacks or users. Confirm
  # there are no scaling policies, then stop the fleet.
  fleet_policies=$(p29 application-autoscaling describe-scaling-policies --service-namespace appstream \
    --resource-id "fleet/$fleet_name" --scalable-dimension appstream:fleet:DesiredCapacity --query 'length(ScalingPolicies)')
  if [[ $fleet_policies == 0 ]]; then
    p29 appstream stop-fleet --name "$fleet_name" > /dev/null
  fi
  fleet_state=$(p29 appstream describe-fleets --names "$fleet_name" --query 'Fleets[0].State')

  scan_pro29v fixed

  python3 - "$dir" "$region" "$app_name" "$app_arn" "$mwaa_name" "$mwaa_arn" "$doc_name" "$doc_arn" \
    "$fleet_name" "$fleet_arn" "$fleet_class" "$app_tag" "$mwaa_tag" "$doc_tag" "$fleet_tag" \
    "$app_state" "$mwaa_left" "$snapshot_state" "$doc_left" "$fleet_policies" "$fleet_state" \
    "$mwaa_bucket" "$vpc" "$sub_a" "$sub_b" "$sg" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    directory, region, app_name, app_arn, mwaa_name, mwaa_arn, doc_name, doc_arn,
    fleet_name, fleet_arn, fleet_class, app_tag, mwaa_tag, doc_tag, fleet_tag,
    app_state, mwaa_left, snapshot_state, doc_left, fleet_policies, fleet_state,
    mwaa_bucket, vpc, sub_a, sub_b, sg,
) = sys.argv[1:]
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


def matches(run, check, resource):
    return [
        f for f in (run.get("findings") or [])
        if f.get("check") == check and f.get("region") == region and (f.get("key") or f.get("resource")) == resource
    ]


def one(run, check, resource):
    got = matches(run, check, resource)
    if len(got) != 1:
        fail(f"expected one {check} for {resource!r}, got {len(got)}", run)
    return got[0]


before, partial, fixed = (load_json(output / f"{name}.json", {}) for name in ("before", "partial", "fixed"))
list_reads = (
    ("AppRunner", "ListServices"), ("MWAA", "ListEnvironments"),
    ("DocDB Elastic", "ListClusters"), ("AppStream", "DescribeFleets"),
)
detail_reads = (
    ("AppRunner", "DescribeService"), ("AppRunner", "DescribeAutoScalingConfiguration"),
    ("MWAA", "GetEnvironment"), ("DocDB Elastic", "GetCluster"),
    ("CloudWatch", "ListMetrics"), ("CloudWatch", "GetMetricData"), ("Pricing", "GetProducts"),
)
for run in (before, partial, fixed):
    if (run.get("plan") != "team" or run.get("regions") != [region]
            or not run.get("account") or run.get("account") != before.get("account")):
        fail(f"plan/regions/account: {run.get('plan')} {run.get('regions')} {run.get('account')}", run)
    if any(skip.get("what") == "pricing:GetProducts" for skip in (run.get("skipped") or [])):
        fail("Price List read failed", run)
    calls = (run.get("run") or {}).get("calls") or []
    for service, op in list_reads + (() if run is fixed else detail_reads):
        reads = [c for c in calls if (c.get("service"), c.get("operation"), c.get("region")) == (service, op, region)]
        if not any(c.get("outcome") == "ok" for c in reads):
            fail(f"expected successful {service} {op} through the read-only guard, got {reads}", run)
    for call in calls:
        if call.get("outcome") == "refused" or not call.get("operation", "").startswith(
            ("Describe", "List", "Get", "Head", "BatchGet", "Lookup", "Search")
        ):
            fail(f"unexpected AWS call from scan: {call}", run)

if (app_tag, mwaa_tag, doc_tag, fleet_tag) != ("partial",) * 4:
    fail(f"partial tags were not applied: {app_tag!r}, {mwaa_tag!r}, {doc_tag!r}, {fleet_tag!r}", partial)
if (app_state, mwaa_left, snapshot_state, doc_left, fleet_policies, fleet_state) != ("PAUSED", "0", "ACTIVE", "0", "0", "STOPPED"):
    fail(f"fixture fix state: App Runner={app_state!r}, MWAA remaining={mwaa_left!r}, "
         f"DocDB snapshot={snapshot_state!r}/clusters remaining={doc_left!r}, "
         f"AppStream scaling policies={fleet_policies!r}/state={fleet_state!r}", fixed)

# The four services use the Price List rows in e2e-moto.sh and the common
# 730 hours per month (internal/pricing/pricing.go:11).
hours = 730
priced = {
    "idle-apprunner-service": (
        app_name, app_arn, 2 * 2 * 0.007 * hours, "medium", {"state": "RUNNING"},
        "2 minimum provisioned instances × 2 GB each", "CPUUtilization reported on each of 14 full UTC days",
        "# Pause the App Runner service",
    ),
    "idle-mwaa": (
        mwaa_name, mwaa_arn, 0.49 * hours, "high", {"name": mwaa_name, "class": "mw1.small"},
        "scheduler alive and no tasks ran in 14 days", "daily Maximum 0 on each of 14 full UTC days",
        f"# aws mwaa delete-environment --name {mwaa_name}",
    ),
    "idle-docdb-elastic": (
        doc_name, doc_arn, (1 * 2 * 2) * 0.132 * hours + 10 * 0.300, "medium", {"state": "ACTIVE"},
        "1 shards × 2 nodes per shard × 2 vCPUs per node, 10.00 GiB", "VolumeBytesUsed reported on each of 14 full UTC days",
        "# Take and verify a manual snapshot or export before deleting",
    ),
    "idle-appstream-fleet": (
        fleet_name, fleet_arn, min(2, 3) * 0.025 * hours, "medium",
        {"instance_type": fleet_class, "mode": "ON_DEMAND", "instances": "3"},
        "over 14 full days", "zero peak session use throughout the observation window",
        "# Confirm scheduled streaming needs and scaling policies, then reduce capacity or stop the fleet.",
    ),
}
originals = {}
resolved = (fixed.get("diff") or {}).get("resolved") or []
for check, (name, arn, amount, confidence, facts, detail, evidence, fix) in priced.items():
    orig = one(before, check, arn)
    again = one(partial, check, arn)
    for run, finding in ((before, orig), (partial, again)):
        if not finding.get("priced") or not math.isclose(finding.get("monthly_usd", 0), amount, abs_tol=0.01):
            fail(f"{check}: expected ${amount:.2f}/mo, got {finding.get('monthly_usd')}", run)
        if finding.get("resource") != name or finding.get("confidence") != confidence or detail not in finding.get("detail", ""):
            fail(f"{check}: unexpected fixture name, confidence or detail", run)
        if not any(evidence in entry for entry in (finding.get("evidence") or [])):
            fail(f"{check}: expected evidence containing {evidence!r}", run)
        if not any(entry.startswith(fix) for entry in (finding.get("fix") or [])):
            fail(f"{check}: expected fix starting with {fix!r}", run)
        for field, value in dict(facts, arn=arn, window_days="14").items():
            if (finding.get("facts") or {}).get(field) != value:
                fail(f"{check}: expected fact {field}={value!r}", run)
    finding_id = orig.get("id")
    if not finding_id or (again.get("id"), again.get("monthly_usd")) != (finding_id, orig.get("monthly_usd")):
        fail(f"{check}: retagging changed the finding ID or amount", partial)
    originals[finding_id] = orig
    if matches(fixed, check, arn):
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
            "e2e-pro29v-" in label or any(ref in label for ref in (mwaa_bucket, vpc, sub_a, sub_b, sg, doc_arn))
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
entries = load_json(output / "history" / before["account"] / "ledger.json", fixed) or []
for finding_id, orig in originals.items():
    booked = [e for e in entries if e.get("id") == finding_id]
    fields = ("check", "region", "resource", "monthly_usd")
    if len(booked) != 1 or any(booked[0].get(field) != orig.get(field) for field in fields):
        fail(f"{orig.get('check')}: expected one matching ledger entry, got {booked}", fixed)

print("E2E PASS (pro 11-29v): idle-apprunner-service, idle-mwaa, idle-docdb-elastic, idle-appstream-fleet")
PY
)
