# Sourced by e2e-moto.sh after e2e-pro29e.sh. Pro checks: idle-ec2,
# idle-attached-ebs, ebs-provisioned-performance, burstable-surplus-credits.
# Fixture: t4g.medium idle/ec2/perf hosts (On-Demand, e2e-fixture=pro29f, no managed
# tags); t3.large burst host (unlimited credits); gp3 data volumes /dev/sdf on ebs_host
# and perf_host; pro29f DescribeVolumes/DescribeInstances shim backdates 30d for age gates.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29f.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29f() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  vpc=$(p29 ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId')
  sub=$(p29 ec2 describe-subnets --filters Name=vpc-id,Values="$vpc" Name=availability-zone,Values="${region}a" --query 'Subnets[0].SubnetId')
  arm_ami=$(p29 ec2 describe-images --owners amazon --filters Name=architecture,Values=arm64 'Name=name,Values=al2022-ami-*' --query 'Images[0].ImageId')
  x86_ami=$(p29 ec2 describe-images --owners amazon --filters Name=architecture,Values=x86_64 'Name=name,Values=al2022-ami-*' --query 'Images[0].ImageId')
  spec='ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29f-idle},{Key=e2e-fixture,Value=pro29f}]'

  idle_id=$(p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.medium --count 1 --subnet-id "$sub" \
    --no-associate-public-ip-address --tag-specifications "$spec" --query 'Instances[0].InstanceId')

  spec='ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29f-ebs},{Key=e2e-fixture,Value=pro29f}]'
  ebs_host=$(p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.medium --count 1 --subnet-id "$sub" \
    --no-associate-public-ip-address --tag-specifications "$spec" --query 'Instances[0].InstanceId')

  spec='ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29f-perf},{Key=e2e-fixture,Value=pro29f}]'
  perf_host=$(p29 ec2 run-instances --image-id "$arm_ami" --instance-type t4g.medium --count 1 --subnet-id "$sub" \
    --no-associate-public-ip-address --tag-specifications "$spec" --query 'Instances[0].InstanceId')

  # Burstable: t3.large Linux On-Demand, unlimited CPU credits (surplus metric), not nano/micro.
  spec='ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29f-burst},{Key=e2e-fixture,Value=pro29f}]'
  burst_id=$(p29 ec2 run-instances --image-id "$x86_ami" --instance-type t3.large --count 1 --subnet-id "$sub" \
    --credit-specification CpuCredits=unlimited --no-associate-public-ip-address --tag-specifications "$spec" \
    --query 'Instances[0].InstanceId')

  idle_vol=$(p29 ec2 create-volume --availability-zone "${region}a" --size 100 --volume-type gp3 \
    --tag-specifications 'ResourceType=volume,Tags=[{Key=Name,Value=e2e-pro29f-idle-data},{Key=e2e-fixture,Value=pro29f}]' \
    --query VolumeId)
  p29 ec2 attach-volume --volume-id "$idle_vol" --instance-id "$ebs_host" --device /dev/sdf > /dev/null

  perf_vol=$(p29 ec2 create-volume --availability-zone "${region}a" --size 100 --volume-type gp3 --iops 8000 --throughput 500 \
    --tag-specifications 'ResourceType=volume,Tags=[{Key=Name,Value=e2e-pro29f-perf-data},{Key=e2e-fixture,Value=pro29f}]' \
    --query VolumeId)
  p29 ec2 attach-volume --volume-id "$perf_vol" --instance-id "$perf_host" --device /dev/sdf > /dev/null

  python3 - "$dir" "$region" "$idle_id" "$ebs_host" "$perf_host" "$burst_id" "$idle_vol" "$perf_vol" <<'PY'
# Fixture gates (see check code): idle-ec2 — EC2IdleCandidate (running On-Demand, no ASG/EKS
# tags), days(LaunchTime)>=0; EC2LooksIdle <=2% avg CPU, peak <=10%, net <=5 MiB/day;
# Reporting ec2:id. idle-attached-ebs — data volume on running host, not root/EMR;
# EBSOps==0, Reporting ebs:vol, ages>=0. ebs-provisioned-performance — gp3 over free caps,
# volume >=14d (moto DescribeVolumes shim), not idleEBS (ops>0), EBSPerformance unthrottled
# peaks. burstable-surplus-credits — t3.large RunInstances, surplus cover>=7d, save>$5 vs m7i.large (BurstableFixedAlt).
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

(output, region, idle_id, ebs_host, perf_host, burst_id, idle_vol, perf_vol) = sys.argv[1:9]
now = datetime.now(timezone.utc)
# tail statMetrics (idle EC2 + EBS ops/idle): [now-max(days,1)*24h, now), period 86400 s.
in_a = now - timedelta(hours=20)
in_b = now - timedelta(hours=14)
# loadEBSPerformance readStatMetrics completeDays: fullUsageWindow → [UTC end-1d, UTC end).
perf_end = now.replace(hour=0, minute=0, second=0, microsecond=0)
perf_day = perf_end - timedelta(days=1)
# loadBurstableSurplusMetrics strictPeriodSeries: 300 s Sum, 7d span, EndTime UTC midnight.
burst_end = perf_end
burst_start = burst_end - timedelta(days=7)


def point(metric, value, at, **dims):
    return {"MetricName": metric, "Value": value, "Timestamp": at.isoformat(),
            "Dimensions": [{"Name": k, "Value": v} for k, v in dims.items()]}


def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i : i + 250]))


def inst_dims(iid):
    return {"InstanceId": iid}


def vol_dims(vid):
    return {"VolumeId": vid}


# EC2 NetworkIn/NetworkOut Sum (daily): only idle_id must stay under 5 MiB/day total.
pts_avg = []
pts_max = []
pts_net = []
for at in (in_a, in_b):
    pts_avg.append(point("CPUUtilization", 1.0, at, **inst_dims(idle_id)))
    pts_avg.append(point("CPUUtilization", 45.0, at, **inst_dims(ebs_host)))
    pts_avg.append(point("CPUUtilization", 45.0, at, **inst_dims(perf_host)))
    pts_avg.append(point("CPUUtilization", 45.0, at, **inst_dims(burst_id)))
    pts_max.append(point("CPUUtilization", 1.5, at, **inst_dims(idle_id)))
    for iid in (ebs_host, perf_host, burst_id):
        pts_max.append(point("CPUUtilization", 45.0, at, **inst_dims(iid)))
    pts_net.append(point("NetworkIn", 400.0, at, **inst_dims(idle_id)))
    pts_net.append(point("NetworkOut", 400.0, at, **inst_dims(idle_id)))
write_batches("ec2-cpu-avg", pts_avg)
write_batches("ec2-cpu-max", pts_max)
write_batches("ec2-net", pts_net)

# EBS tail: VolumeIdleTime (reporting ebs:vol) + VolumeReadOps/WriteOps Sum, same 24h window.
pts = []
for at in (in_a, in_b):
    pts.append(point("VolumeIdleTime", 3600.0, at, **vol_dims(idle_vol)))
    pts.append(point("VolumeReadOps", 0.0, at, **vol_dims(idle_vol)))
    pts.append(point("VolumeWriteOps", 0.0, at, **vol_dims(idle_vol)))
    pts.append(point("VolumeIdleTime", 60.0, at, **vol_dims(perf_vol)))
    pts.append(point("VolumeReadOps", 50.0, at, **vol_dims(perf_vol)))
    pts.append(point("VolumeWriteOps", 50.0, at, **vol_dims(perf_vol)))
write_batches("ebs-idle", pts)

# EBS perf: daily Maximum (IOPS/throughput) and daily Sum (exceeded checks == 0) on perf_day UTC.
pts = []
for m, v in (
    ("VolumeAvgIOPS", 2101.0),
    ("VolumeAvgThroughput", 180.0 * 1024.0),
    ("VolumeIOPSExceededCheck", 0.0),
    ("VolumeThroughputExceededCheck", 0.0),
):
    pts.append(point(m, v, perf_day, **vol_dims(perf_vol)))
write_batches("ebs-perf", pts)

# Burstable: one 5-minute Sum per UTC day (strict Period 300), seven days before burst_end.
credits_per_day = 15000.0 / 7.0
pts = []
t = burst_start
while t < burst_end:
    at = t.replace(hour=12, minute=0, second=0, microsecond=0)
    pts.append(point("CPUSurplusCreditsCharged", credits_per_day, at, **inst_dims(burst_id)))
    t += timedelta(days=1)
write_batches("burst", pts)
PY

  for batch in "$dir"/ec2-cpu-avg-*.json "$dir"/ec2-cpu-max-*.json "$dir"/ec2-net-*.json "$dir"/burst-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/EC2 --metric-data "file://$batch"
  done
  for batch in "$dir"/ebs-idle-*.json "$dir"/ebs-perf-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/EBS --metric-data "file://$batch"
  done

  scan_pro29f before

  for iid in "$idle_id" "$ebs_host" "$perf_host" "$burst_id"; do
    p29 ec2 create-tags --resources "$iid" --tags Key=costhound-e2e,Value=partial > /dev/null
  done
  for vid in "$idle_vol" "$perf_vol"; do
    p29 ec2 create-tags --resources "$vid" --tags Key=costhound-e2e,Value=partial > /dev/null
  done
  scan_pro29f partial

  p29 ec2 stop-instances --instance-ids "$idle_id" > /dev/null

  p29 ec2 detach-volume --volume-id "$idle_vol" --instance-id "$ebs_host" > /dev/null
  p29 ec2 delete-volume --volume-id "$idle_vol" > /dev/null

  target_iops=3100
  target_throughput=258
  p29 ec2 modify-volume --volume-id "$perf_vol" --iops "$target_iops" --throughput "$target_throughput" > /dev/null

  alt_type=m7i.large
  p29 ec2 stop-instances --instance-ids "$burst_id" > /dev/null
  p29 ec2 modify-instance-attribute --instance-id "$burst_id" --instance-type "{\"Value\": \"$alt_type\"}" > /dev/null
  p29 ec2 start-instances --instance-ids "$burst_id" > /dev/null
  scan_pro29f fixed

  python3 - "$dir" "$region" "$idle_id" "$ebs_host" "$burst_id" "$idle_vol" "$perf_vol" "$target_iops" "$target_throughput" "$alt_type" <<'PY'
import json
import math
from pathlib import Path
import sys

(output, region, idle_id, ebs_host, burst_id, idle_vol, perf_vol, target_iops_s, target_throughput_s, alt_type) = sys.argv[1:]
output = Path(output)
target_iops, target_throughput = int(target_iops_s), int(target_throughput_s)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS_MONTH = 730.0
BURST_DAYS_MONTH = 30.4
GP3_GB = 0.08
GP3_IOPS = 0.005
GP3_THRUP = 0.04
GP3_FREE_IOPS = 3000
GP3_FREE_THR = 125
T4G_HOUR = 0.0336
T3_LARGE_HOUR = 0.0832
M7I_LARGE_HOUR = 0.1008  # live Price List us-east-1, checked 2026-11-29
T3_CREDIT = 0.05


def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} parked={run.get('parked', [])} "
        f"unjudged={run.get('unjudged', [])} skipped={run.get('skipped')}")


def matches(report, check, resource):
    return sorted(
        [f for f in report.get("findings", []) if f["check"] == check and f.get("key", f["resource"]) == resource],
        key=lambda f: f.get("id", f["resource"]),
    )


def ebs_gp3_monthly(size, iops, thr):
    cost = size * GP3_GB
    if iops > GP3_FREE_IOPS:
        cost += (iops - GP3_FREE_IOPS) * GP3_IOPS
    if thr > GP3_FREE_THR:
        cost += (thr - GP3_FREE_THR) * GP3_THRUP
    return cost


for run in (before, partial, fixed):
    if run.get("plan") != "team" or run.get("regions") != [region]:
        fail(f"plan/regions: {run.get('plan')} {run.get('regions')}", run)

idle_amt = T4G_HOUR * HOURS_MONTH
idle_ebs_amt = ebs_gp3_monthly(100, GP3_FREE_IOPS, GP3_FREE_THR)
peak_iops, peak_thr = 2101.0, 180.0
iops, thr = 8000, 500
t_iops = int(min(iops, max(GP3_FREE_IOPS, math.ceil(peak_iops / 70.0) * 100)))
t_thr = int(min(thr, max(GP3_FREE_THR, math.ceil(peak_thr * 100 / 70.0))))
required = ((int(t_thr) * 4 + 99) // 100) * 100
t_iops = max(t_iops, min(required, iops))
perf_amt = max(ebs_gp3_monthly(100, iops, thr) - ebs_gp3_monthly(100, t_iops, t_thr), 5.0)
credits = 15000.0
cover = 7
burst_amt = credits / 60.0 * T3_CREDIT / cover * BURST_DAYS_MONTH - max(0.0, M7I_LARGE_HOUR - T3_LARGE_HOUR) * HOURS_MONTH

expected = {
    "idle-ec2": (idle_id, idle_amt, {"instance": idle_id, "type": "t4g.medium"}),
    "idle-attached-ebs": (idle_vol, idle_ebs_amt, {"volume": idle_vol, "instance": ebs_host}),
    "ebs-provisioned-performance": (
        perf_vol,
        perf_amt,
        {"volume": perf_vol, "target_iops": str(target_iops), "target_throughput": str(target_throughput)},
    ),
    "burstable-surplus-credits": (
        burst_id,
        burst_amt,
        {"instance": burst_id, "type": "t3.large", "alternative": alt_type, "window_days": str(cover)},
    ),
}

original = {}
for check, (res, amount, facts) in expected.items():
    got = matches(before, check, res)
    if len(got) != 1:
        fail(f"before {check}: want one finding for {res}", before)
    f = original[check] = got[0]
    if not f.get("priced") or not math.isclose(f.get("monthly_usd", 0), amount, abs_tol=0.08):
        fail(f"before {check}: amount want {amount:.4f} got {f.get('monthly_usd')}", before)
    for k, v in facts.items():
        if f.get("facts", {}).get(k) != v:
            fail(f"before {check}: fact {k} want {v!r} got {f.get('facts', {}).get(k)!r}", before)

for check, (res, _amount, _facts) in expected.items():
    if not matches(partial, check, res):
        fail(f"partial {check}: finding must remain", partial)
if partial.get("ledger", {}).get("this_run_fixes", 0) != 0:
    fail("partial: must not book", partial)

for check, (res, _amount, _facts) in expected.items():
    if matches(fixed, check, res):
        fail(f"fixed {check}: finding must be gone", fixed)
resolved = sorted(fixed.get("diff", {}).get("resolved") or [], key=lambda d: d.get("id", ""))
for check, (_res, _amt, _facts) in expected.items():
    if not any(d.get("id") == original[check].get("id") for d in resolved):
        fail(f"fixed {check}: missing from diff.resolved", fixed)

entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") in expected}
if set(booked) != set(expected):
    fail(f"ledger: want {set(expected)} got {set(booked)}", fixed)
for check, e in booked.items():
    f = original[check]
    if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (f.get("id"), f.get("resource"), f.get("monthly_usd")):
        fail(f"ledger mismatch {check}: {e} vs {f}", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != len(expected):
    fail(f"fixed: ledger must book {len(expected)} fixes", fixed)

print(
    "E2E PASS (pro 11-29f): idle-ec2, idle-attached-ebs, "
    "ebs-provisioned-performance, burstable-surplus-credits"
)
PY
)