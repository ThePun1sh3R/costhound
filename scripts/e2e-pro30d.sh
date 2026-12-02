# Sourced by e2e-moto.sh after e2e-pro30b.sh. Team check off-hours, kind ecs.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro30d.XXXXXX)
  p30() { q --region "$region" "$@"; }
  scan_pro30d() {
    XDG_CACHE_HOME="$PWD/$dir/cache" "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  cluster=e2e-pro30d
  idle=e2e-pro30d-idle
  busy=e2e-pro30d-busy
  prod=e2e-pro30d-prod
  family=e2e-pro30d-task
  tag='key=e2e-fixture,value=pro30d'
  vpc=$(p30 ec2 create-vpc --cidr-block 10.96.0.0/16 --query Vpc.VpcId)
  subnet=$(p30 ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.96.1.0/24 --query Subnet.SubnetId)
  sg=$(p30 ec2 create-security-group --group-name "$cluster" --description "$cluster" --vpc-id "$vpc" --query GroupId)
  # The cluster carries no environment tag, so the production service cannot
  # inherit a non-production tag. ARM64 and high daily peaks keep sizing silent.
  p30 ecs create-cluster --cluster-name "$cluster" --tags "$tag" > /dev/null
  p30 ecs register-task-definition --family "$family" --requires-compatibilities FARGATE \
    --network-mode awsvpc --cpu 1024 --memory 2048 \
    --runtime-platform cpuArchitecture=ARM64,operatingSystemFamily=LINUX \
    --container-definitions '[{"name":"app","image":"nginx","essential":true}]' > /dev/null
  create_service() {
    p30 ecs create-service --cluster "$cluster" --service-name "$1" \
      --task-definition "$family" --desired-count 2 --launch-type FARGATE --scheduling-strategy REPLICA \
      --network-configuration "awsvpcConfiguration={subnets=[$subnet],securityGroups=[$sg]}" \
      --tags "$tag" "key=Environment,value=$2" --query service.serviceArn
  }
  idle_arn=$(create_service "$idle" dev)
  busy_arn=$(create_service "$busy" dev)
  prod_arn=$(create_service "$prod" production)
  account=$(p30 sts get-caller-identity --query Account)

  python3 - "$dir" "$cluster" "$idle" "$busy" "$prod" <<'PY'
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

directory, cluster, idle, busy, prod = sys.argv[1:]
output = Path(directory)
hour = timedelta(hours=1)
end = datetime.now(timezone.utc).replace(minute=0, second=0, microsecond=0)


def dimensions(service):
    return [{"Name": "ClusterName", "Value": cluster}, {"Name": "ServiceName", "Value": service}]


metrics = ("CPUUtilization", "MemoryUtilization")
points = []
# Four weeks of hourly AWS/ECS Maximum data, with a few hours of padding
# for scans crossing an hour boundary. Idle and prod use the same 20:00–08:00
# UTC quiet window daily. The busy control stays above at least one threshold.
for offset in range(-4 * 168 - 3, 4):
    at = end + offset * hour
    active = 8 <= at.hour < 20
    for service in (idle, busy, prod):
        cpu, mem = (90, 90) if active else (2, 4)
        if service == busy:
            cpu, mem = (90, 4) if at.hour % 2 == 0 else (2, 90)
        for metric, value in zip(metrics, (cpu, mem)):
            points.append({"MetricName": metric, "Value": value, "Unit": "Percent",
                           "Timestamp": at.isoformat(), "Dimensions": dimensions(service)})

for i in range(0, len(points), 1000):
    (output / f"offhours-{i}.json").write_text(json.dumps(points[i:i + 1000]))

# Probe the latest complete night before and after the Moto tag shim removes it.
dark_end = end.replace(hour=8)
if dark_end > end:
    dark_end -= timedelta(days=1)
dark_start = dark_end - 12 * hour
(output / "dark-start").write_text(str(int(dark_start.timestamp())))
(output / "night-query.json").write_text(json.dumps({
    "StartTime": dark_start.isoformat(),
    "EndTime": dark_end.isoformat(),
    "MetricDataQueries": [
        {"Id": ident, "MetricStat": {
            "Metric": {"Namespace": "AWS/ECS", "MetricName": metric, "Dimensions": dimensions(idle)},
            "Period": 3600, "Stat": "Maximum"}}
        for ident, metric in zip(("cpu", "mem"), metrics)
    ],
}))
PY
  for batch in "$dir"/offhours-*.json; do
    p30 cloudwatch put-metric-data --namespace AWS/ECS --metric-data "file://$batch" > /dev/null
  done
  probe_night() {
    aws --region "$region" cloudwatch get-metric-data \
      --cli-input-json "file://$dir/night-query.json" --output json > "$dir/$1-night.json"
  }
  probe_night before
  scan_pro30d before

  scaling=(--service-namespace ecs --scalable-dimension ecs:service:DesiredCount --resource-id "service/$cluster/$idle")
  p30 application-autoscaling register-scalable-target "${scaling[@]}" --min-capacity 2 --max-capacity 2 \
    --suspended-state ScheduledScalingSuspended=true > /dev/null
  p30 application-autoscaling put-scheduled-action "${scaling[@]}" \
    --scheduled-action-name costhound-off-hours-stop-1 --schedule 'cron(0 20 ? * * *)' --timezone UTC \
    --scalable-target-action MinCapacity=0,MaxCapacity=0 > /dev/null
  p30 application-autoscaling put-scheduled-action "${scaling[@]}" \
    --scheduled-action-name costhound-off-hours-start-1 --schedule 'cron(0 7 ? * * *)' --timezone UTC \
    --scalable-target-action MinCapacity=2,MaxCapacity=2 > /dev/null

  # Configured schedules suppress the recommendation even while suspended.
  # The suspended stop cannot verify a fix, so the prior finding parks.
  scan_pro30d partial
  ledger="$dir/history/$account/ledger.json"
  if [[ -f $ledger ]]; then
    cp "$ledger" "$dir/partial-ledger.json"
  fi

  p30 application-autoscaling register-scalable-target "${scaling[@]}" --min-capacity 2 --max-capacity 2 \
    --suspended-state ScheduledScalingSuspended=false > /dev/null
  p30 ecs tag-resource --resource-arn "$idle_arn" \
    --tags "key=e2e-dark-start,value=$(<"$dir/dark-start")" > /dev/null
  probe_night fixed
  scan_pro30d fixed
  if [[ -f $ledger ]]; then
    cp "$ledger" "$dir/fixed-ledger.json"
  fi

  p30 application-autoscaling deregister-scalable-target "${scaling[@]}" > /dev/null
  p30 ecs delete-service --cluster "$cluster" --service "$idle" --force > /dev/null
  left=$(p30 ecs list-services --cluster "$cluster" --query "length(serviceArns[?@=='$idle_arn'])")
  [[ "$left" == 0 ]] || { echo "e2e-pro30d: $idle still listed after delete"; exit 1; }
  scan_pro30d deleted

  python3 - "$dir" "$region" "$account" "$cluster" "$idle" "$idle_arn" "$busy_arn" "$prod_arn" <<'PY'
from pathlib import Path
import json
import math
import sys

directory, region, account, cluster, idle, idle_arn, busy_arn, prod_arn = sys.argv[1:]
output = Path(directory)
key = "ecs/" + idle_arn
arns = {idle_arn, busy_arn, prod_arn}
keys = {"ecs/" + arn for arn in arns}


def read(name):
    return json.loads((output / name).read_text())


def fixture_findings(findings):
    return [f for f in findings or [] if f.get("check") == "off-hours"
            and f.get("region") == region
            and (f.get("key") in keys
                 or (f.get("facts") or {}).get("cluster") == cluster)]


before, partial, fixed, deleted = (read(f"{stage}.json") for stage in ("before", "partial", "fixed", "deleted"))
for run in (before, partial, fixed, deleted):
    assert (run.get("plan"), run.get("regions"), run.get("account")) == ("team", [region], account), run
    calls = (run.get("run") or {}).get("calls") or []
    required = {("ECS", "DescribeServices"), ("ECS", "DescribeTaskDefinition"),
                ("Application Auto Scaling", "DescribeScalableTargets"),
                ("Application Auto Scaling", "DescribeScheduledActions"),
                ("CloudWatch", "GetMetricData"), ("Pricing", "GetProducts")}
    reads = {(c.get("service"), c.get("operation")) for c in calls if c.get("outcome") == "ok"}
    assert required <= reads, (required - reads, run.get("skipped"), calls)
    assert all(c.get("outcome") != "refused" for c in calls), calls
    assert not any(s.get("what") == "pricing:GetProducts" for s in run.get("skipped") or []), run.get("skipped")
    observed = (run.get("off_hours_ecs") or {}).get("|" + region, {})
    # The report omits false stop and non_prod fields.
    expected = {busy_arn: {"non_prod": True}, prod_arn: {}}
    if run is not deleted:
        expected[idle_arn] = {"non_prod": True}
        if run is fixed:
            expected[idle_arn]["stop"] = True
    assert {arn: observed[arn] for arn in arns if arn in observed} == expected, observed

found = fixture_findings(before.get("findings"))
assert len(found) == 1 and found[0].get("key") == key, (found, before.get("unjudged"), before.get("skipped"))
original = found[0]
assert original.get("id") and original.get("priced") and original.get("confidence") == "medium", original
assert original.get("resource") == f"{idle} ({cluster})", original
facts = {"kind": "ecs", "arn": idle_arn, "cluster": cluster, "service": idle,
         "arch": "ARM64", "os": "LINUX", "tasks": "2", "cpu": "1024", "memory": "2048",
         "weeks": "4", "idle_hours": "84", "saved_hours": "70"}
assert all(original["facts"].get(k) == v for k, v in facts.items()), original
# Reuse the two us-east-1 Linux ARM64 AmazonECS Price List rows from 29l.
saving = 2 * (0.03238 + 2 * 0.00356) * 70 * 730 / 168
assert math.isclose(original["monthly_usd"], saving, abs_tol=0.01), (saving, original)

for stage, count in (("before", 12), ("fixed", 0)):
    rows = read(f"{stage}-night.json")["MetricDataResults"]
    assert len(rows) == 2 and {r["Id"]: len(r.get("Values") or []) for r in rows} == {
        "cpu": count, "mem": count}, (stage, rows)


def ledger_rows(entries):
    return [e for e in entries or [] if e.get("id") == original["id"]]


def ledger_summary(run, expected_fixes, expected_usd):
    ledger = run.get("ledger") or {}
    assert ledger.get("this_run_fixes", 0) == expected_fixes, ledger
    assert math.isclose(ledger.get("this_run_monthly_usd", 0), expected_usd, abs_tol=0.01), ledger


for run in (partial, fixed, deleted):
    assert not fixture_findings(run.get("findings")), run.get("findings")
    resolved = fixture_findings((run.get("diff") or {}).get("resolved"))
    pending = fixture_findings(run.get("pending_off_hours"))
    parked = [p for p in (run.get("parked") or []) if p.endswith("|off-hours|" + key)]
    if run is partial:
        assert len(parked) == 1 and len(pending) == 1 and not resolved, (parked, pending, resolved)
        assert pending[0]["id"] == original["id"] and pending[0]["monthly_usd"] == original["monthly_usd"], pending
        path = output / "partial-ledger.json"
        assert not path.exists() or not ledger_rows(read(path.name)), path
        ledger_summary(run, 0, 0)
    else:
        assert not parked and not run.get("pending_off_hours"), (parked, run.get("pending_off_hours"))
        if run is fixed:
            assert len(resolved) == 1 and resolved[0]["id"] == original["id"], resolved
            assert resolved[0]["monthly_usd"] == original["monthly_usd"], resolved
            ledger_summary(run, 1, saving)
        else:
            assert not resolved, resolved
            ledger_summary(run, 0, 0)

booked = ledger_rows(read("fixed-ledger.json"))
fields = ("check", "region", "resource", "monthly_usd")
assert len(booked) == 1 and all(booked[0][f] == original[f] for f in fields), booked
assert ledger_rows(read(f"history/{account}/ledger.json")) == booked, booked
print("E2E PASS (pro 11-30d): off-hours Fargate service parks, books once, and stays booked after deletion")
PY
)
