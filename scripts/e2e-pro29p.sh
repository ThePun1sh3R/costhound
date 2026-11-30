# Sourced by e2e-moto.sh after e2e-pro29n.sh. Checks: backup-orphans,
# orphan-alarm, idle-fsx, ec2-graviton (Free-plan check; scanned with Pro license).
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29p.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29p() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29p'
  # Own CIDRs (29n: 10.56-10.57; 29o: 10.58-10.61): graviton 10.62, FSx 10.63.

  # --- backup-orphans (hygiene.go): EBS/EC2 recovery points whose ResourceArn
  # names a volume/instance not in the region's live lists. Status COMPLETED.
  # Unpriced by design (PriceCostOnly; no MonthlyUSD). Moto has no recovery
  # points: PYMOTO seeds ListRecoveryPointsByBackupVault for e2e-pro29p- vaults.
  vault_name=e2e-pro29p-vault
  p29 backup create-backup-vault --backup-vault-name "$vault_name" \
    --backup-vault-tags e2e-fixture=pro29p > /dev/null
  vault_arn=$(p29 backup describe-backup-vault --backup-vault-name "$vault_name" --query BackupVaultArn)
  orphan_vol=vol-e2e29pgone0001

  # --- orphan-alarm (alarms.go): AlarmsListed; one AWS/ metric; not Math /
  # InComposite / Scaling; State=INSUFFICIENT_DATA; Updated (>= Transitioned)
  # at least OrphanAlarmDays (30) ago; dimension in orphanDims whose Exists
  # list is complete and does not contain the resource. High-res (period<60)
  # never takes the free 10 (AlarmFreeTier). byID InstanceId → uncommented fix.
  # Gone instance id (no live instance): Exists["InstanceId"] won't contain it.
  # PYMOTO DescribeAlarms CBOR + backdated StateUpdatedTimestamp for e2e-pro29p-.
  alarm_name=e2e-pro29p-orphan-cpu
  gone_inst=i-e2e29pgone00001
  p29 cloudwatch put-metric-alarm --alarm-name "$alarm_name" \
    --namespace AWS/EC2 --metric-name CPUUtilization --statistic Average \
    --period 10 --evaluation-periods 1 --threshold 80 \
    --comparison-operator GreaterThanThreshold \
    --dimensions "Name=InstanceId,Value=$gone_inst" \
    --treat-missing-data missing \
    --tags "$tag" > /dev/null
  p29 cloudwatch set-alarm-state --alarm-name "$alarm_name" \
    --state-value INSUFFICIENT_DATA --state-reason e2e-pro29p-orphan > /dev/null
  alarm_arn=$(p29 cloudwatch describe-alarms --alarm-names "$alarm_name" --query 'MetricAlarms[0].AlarmArn')

  # --- idle-fsx (fsx_pro.go): Usage.Tail.FSx; Lifecycle AVAILABLE; Created
  # before window start (midnight-UTC − max(usageDays,30)d); OpenZFS gauge
  # StorageCapacity Maximum complete every day; client I/O Sum 0 (absent = 0;
  # do NOT plant zero client points that mark use). Not ONTAP mirror / unread
  # volumes. PYMOTO adds Lifecycle+CreationTime (moto omits both).
  fsx_vpc=$(p29 ec2 create-vpc --cidr-block 10.63.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29p-fsx-vpc},{Key=e2e-fixture,Value=pro29p}]" \
    --query Vpc.VpcId)
  fsx_sub=$(p29 ec2 create-subnet --vpc-id "$fsx_vpc" --cidr-block 10.63.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29p-fsx-sub},{Key=e2e-fixture,Value=pro29p}]" \
    --query Subnet.SubnetId)
  fsx_sg=$(p29 ec2 create-security-group --group-name e2e-pro29p-fsx-sg --description e2e-pro29p-fsx \
    --vpc-id "$fsx_vpc" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=e2e-fixture,Value=pro29p}]" \
    --query GroupId)
  fsx_id=$(p29 fsx create-file-system --file-system-type OPENZFS --storage-capacity 64 \
    --storage-type SSD --subnet-ids "$fsx_sub" --security-group-ids "$fsx_sg" \
    --open-zfs-configuration 'DeploymentType=SINGLE_AZ_1,ThroughputCapacity=64,AutomaticBackupRetentionDays=0' \
    --tags Key=Name,Value=e2e-pro29p-fsx Key=e2e-fixture,Value=pro29p \
    --query FileSystem.FileSystemId)
  fsx_arn=$(p29 fsx describe-file-systems --file-system-ids "$fsx_id" --query 'FileSystems[0].ResourceARN')

  # --- ec2-graviton (graviton.go Free; Pro scan): Offered non-nil; LinuxOnDemand
  # x86 (PlatformDetails/UsageOperation via pro29p DescribeInstances patch);
  # GravitonCandidate family; not idle (no CPU series → EC2LooksIdle false);
  # twin offered in AZ (DescribeInstanceTypeOfferings shim). gp3 root avoids
  # gp2-to-gp3. No ASG/EMR/fleet tags. Cost hub ListRecommendations is a
  # known moto gap, so DropCovered cannot hide this finding.
  grav_vpc=$(p29 ec2 create-vpc --cidr-block 10.62.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29p-grav-vpc},{Key=e2e-fixture,Value=pro29p}]" \
    --query Vpc.VpcId)
  grav_sub=$(p29 ec2 create-subnet --vpc-id "$grav_vpc" --cidr-block 10.62.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29p-grav-sub},{Key=e2e-fixture,Value=pro29p}]" \
    --query Subnet.SubnetId)
  ami=$(p29 ec2 describe-images --owners amazon --query "Images[?Platform!='windows'] | [0].ImageId")
  ami_root=$(p29 ec2 describe-images --image-ids "$ami" --query 'Images[0].RootDeviceName')
  grav_inst=$(p29 ec2 run-instances --image-id "$ami" --instance-type m5.large --count 1 \
    --block-device-mappings "[{\"DeviceName\":\"$ami_root\",\"Ebs\":{\"VolumeType\":\"gp3\",\"VolumeSize\":8,\"DeleteOnTermination\":true}}]" \
    --subnet-id "$grav_sub" --no-associate-public-ip-address \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=e2e-pro29p-grav},{Key=e2e-fixture,Value=pro29p}]" \
    --query 'Instances[0].InstanceId')

  python3 - "$dir" "$region" "$fsx_id" <<'PY'
# Metric windows:
# idle-fsx (loadFSxMetrics → readMetricWindow): end=now UTC, start=today
#   00:00 UTC − max(usageDays,30)d, Period 86400. Gauge StorageCapacity
#   Maximum must cover every UTC day (strict). Client I/O Sum: plant nothing
#   (absent series = 0; a listed zero would still be idle, but unused series
#   that only exist as planted names can confuse other readers — skip them).
# orphan-alarm / backup-orphans / ec2-graviton: no CloudWatch usage reads.
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

(output, region, fsx_id) = sys.argv[1:]
now = datetime.now(timezone.utc)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
# 30 idle days + today (scan after midnight still needs today's stamp).
days = 30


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


pts = []
for i in range(days + 1):
    at = midnight - timedelta(days=days - i)
    pts.append(point("StorageCapacity", 64.0, at, [("FileSystemId", fsx_id)]))
write_batches("fsx", pts)
PY

  for batch in "$dir"/fsx-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/FSx --metric-data "file://$batch"
  done

  scan_pro29p before

  p29 backup tag-resource --resource-arn "$vault_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  # Moto CloudWatch TagResource is uneven; retag via put-metric-alarm keeps the finding.
  p29 cloudwatch put-metric-alarm --alarm-name "$alarm_name" \
    --namespace AWS/EC2 --metric-name CPUUtilization --statistic Average \
    --period 10 --evaluation-periods 1 --threshold 80 \
    --comparison-operator GreaterThanThreshold \
    --dimensions "Name=InstanceId,Value=$gone_inst" \
    --treat-missing-data missing \
    --tags Key=e2e-fixture,Value=pro29p Key=costhound-e2e,Value=partial > /dev/null
  p29 cloudwatch set-alarm-state --alarm-name "$alarm_name" \
    --state-value INSUFFICIENT_DATA --state-reason e2e-pro29p-orphan > /dev/null
  p29 fsx tag-resource --resource-arn "$fsx_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 ec2 create-tags --resources "$grav_inst" --tags Key=costhound-e2e,Value=partial > /dev/null
  scan_pro29p partial

  # backup-orphans Fix (hygiene.go): list-recovery-points-by-resource only
  # (review). Delete the orphan point so the finding clears; ledger never books
  # unpriced/cost-only (ledger_pro.go UpdateLedger skips !Priced).
  p29 backup list-recovery-points-by-resource \
    --resource-arn "arn:aws:ec2:${region}:123456789012:volume/${orphan_vol}" > /dev/null || true
  rp_arn=$(p29 backup list-recovery-points-by-backup-vault --backup-vault-name "$vault_name" \
    --query 'RecoveryPoints[0].RecoveryPointArn')
  p29 backup delete-recovery-point --backup-vault-name "$vault_name" \
    --recovery-point-arn "$rp_arn" > /dev/null

  # orphan-alarm Fix (alarms.go byID): describe backup, then delete-alarms.
  p29 cloudwatch describe-alarms --alarm-names "$alarm_name" > "$dir/alarm-backup.json"
  p29 cloudwatch delete-alarms --alarm-names "$alarm_name" > /dev/null

  # idle-fsx Fix (fsx_pro.go OpenZFS): commented delete-file-system with
  # SkipFinalBackup=false + DELETE_CHILD_VOLUMES_AND_SNAPSHOTS.
  p29 fsx delete-file-system --file-system-id "$fsx_id" \
    --open-zfs-configuration 'SkipFinalBackup=false,Options=DELETE_CHILD_VOLUMES_AND_SNAPSHOTS' > /dev/null

  # ec2-graviton Fix (graviton.go): comments only (arm64 rebuild). Terminate
  # the fixture so the finding clears (same idea as public-ipv4 in 29n).
  p29 ec2 terminate-instances --instance-ids "$grav_inst" > /dev/null

  scan_pro29p fixed

  python3 - "$dir" "$region" "$vault_name" "$orphan_vol" "$alarm_name" "$alarm_arn" \
    "$gone_inst" "$fsx_id" "$fsx_arn" "$grav_inst" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    output,
    region,
    vault_name,
    orphan_vol,
    alarm_name,
    alarm_arn,
    gone_inst,
    fsx_id,
    fsx_arn,
    grav_inst,
) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# orphan-alarm high-res: AmazonCloudWatch returns no offer in the fixture
# region → Book keeps HighResAlarmMonth=0.30 (pricing.CWHighResAlarmMonth).
ALARM_MONTH = 0.30
# idle-fsx OpenZFS Single-AZ SSD 64 GiB + 64 MiBps. AmazonFSx rows served by
# PYMOTO for pro29p (live us-east-1 Price List, checked 2026-11-30):
# Storage $0.09/GB-Mo, Throughput $0.26/MiBps-Mo (no extra IOPS above 3/GiB).
FSX_STORAGE = 0.09
FSX_THROUGHPUT = 0.26
FSX_GIB = 64
FSX_MBPS = 64
# ec2-graviton m5.large→m6g.large: Price List rows (same as pricing/ec2_table.go)
# or built-in fallback when unpaidEC2Prices miss one type.
M5_HOUR = 0.096
M6G_HOUR = 0.077
BACKUP_GIB = 10.0
BACKUP_GB_MONTH = 0.05  # pricing.BackupEBSGBMonth; shown in Detail only


def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} parked={run.get('parked', [])} "
        f"unjudged={run.get('unjudged', [])} skipped={run.get('skipped')}"
    )


def matches(report, check, key):
    return sorted(
        [
            f
            for f in report.get("findings", [])
            if f["check"] == check and (f.get("key") or f["resource"]) == key
        ],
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

backup_key = f"volume/{orphan_vol}"  # the finding's Key; its Resource adds " (deleted)"
alarm_key = alarm_name
fsx_key = fsx_id
grav_key = grav_inst  # Key empty → resource label starts with instance id

fsx_amt = FSX_GIB * FSX_STORAGE + FSX_MBPS * FSX_THROUGHPUT
grav_amt = (M5_HOUR - M6G_HOUR) * HOURS

checks = {}

orig_backup = one(before, "backup-orphans", backup_key)
checks["backup-orphans"] = (backup_key, orig_backup)
# Cost-only: hygiene.go emits no MonthlyUSD/Priced; pricing.go PriceCostOnly.
if orig_backup.get("priced") or (orig_backup.get("monthly_usd") or 0) != 0:
    fail(f"backup-orphans must be unpriced/cost-only: {orig_backup}", before)
detail = orig_backup.get("detail") or ""
if vault_name not in detail:
    fail(f"backup-orphans detail missing vault {vault_name!r}: {detail}", before)
# Detail uses %.0f GB from bytes/GiB and money(gb*BackupEBSGBMonth=$0.50).
if "10 GB" not in detail or "$0.50" not in detail:
    fail(f"backup-orphans detail size/cost: {detail}", before)

orig_alarm = one(before, "orphan-alarm", alarm_key)
checks["orphan-alarm"] = (alarm_key, orig_alarm)
if not orig_alarm.get("priced") or not math.isclose(orig_alarm.get("monthly_usd", 0), ALARM_MONTH, abs_tol=0.08):
    fail(f"orphan-alarm amount want {ALARM_MONTH:.4f} got {orig_alarm.get('monthly_usd')}", before)
for k, v in {
    "alarm": alarm_name,
    "namespace": "AWS/EC2",
    "dimension": "InstanceId",
    "resource_id": gone_inst,
    "resolution": "high",
}.items():
    if orig_alarm.get("facts", {}).get(k) != v:
        fail(f"orphan-alarm fact {k} want {v!r} got {orig_alarm.get('facts', {}).get(k)!r}", before)

orig_fsx = one(before, "idle-fsx", fsx_key)
checks["idle-fsx"] = (fsx_key, orig_fsx)
if not orig_fsx.get("priced") or not math.isclose(orig_fsx.get("monthly_usd", 0), fsx_amt, abs_tol=0.08):
    fail(f"idle-fsx amount want {fsx_amt:.4f} got {orig_fsx.get('monthly_usd')}", before)
for k, v in {
    "file_system": fsx_id,
    "fsx_type": "OPENZFS",
    "capacity_gib": str(FSX_GIB),
    "window_days": "30",
}.items():
    if orig_fsx.get("facts", {}).get(k) != v:
        fail(f"idle-fsx fact {k} want {v!r} got {orig_fsx.get('facts', {}).get(k)!r}", before)

# graviton Resource is "i-… (Name)"; Key defaults to Resource. Match by instance fact.
grav_hits = [
    f
    for f in before.get("findings", [])
    if f["check"] == "ec2-graviton" and f.get("facts", {}).get("instance") == grav_inst
]
if len(grav_hits) != 1:
    fail(f"expected one ec2-graviton for {grav_inst!r}, got {len(grav_hits)}", before)
orig_grav = grav_hits[0]
grav_match_key = orig_grav.get("key") or orig_grav["resource"]
checks["ec2-graviton"] = (grav_match_key, orig_grav)
if not orig_grav.get("priced") or not math.isclose(orig_grav.get("monthly_usd", 0), grav_amt, abs_tol=0.08):
    fail(f"ec2-graviton amount want {grav_amt:.4f} got {orig_grav.get('monthly_usd')}", before)
for k, v in {"instance": grav_inst, "from_type": "m5.large", "to_type": "m6g.large"}.items():
    if orig_grav.get("facts", {}).get(k) != v:
        fail(f"ec2-graviton fact {k} want {v!r} got {orig_grav.get('facts', {}).get(k)!r}", before)

for check, (key, _f) in checks.items():
    if check == "ec2-graviton":
        if not [
            f
            for f in partial.get("findings", [])
            if f["check"] == check and f.get("facts", {}).get("instance") == grav_inst
        ]:
            fail(f"partial {check}: finding must remain", partial)
    elif not matches(partial, check, key):
        fail(f"partial {check}: finding must remain", partial)
if partial.get("ledger", {}).get("this_run_fixes", 0) != 0:
    fail("partial: must not book", partial)

for check, (key, _f) in checks.items():
    if check == "ec2-graviton":
        if [
            f
            for f in fixed.get("findings", [])
            if f["check"] == check and f.get("facts", {}).get("instance") == grav_inst
        ]:
            fail(f"fixed {check}: finding must be gone", fixed)
    elif matches(fixed, check, key):
        fail(f"fixed {check}: finding must be gone", fixed)

resolved = sorted(fixed.get("diff", {}).get("resolved") or [], key=lambda d: d.get("id", ""))
for check, (_key, orig) in checks.items():
    if not any(d.get("id") == orig.get("id") for d in resolved):
        fail(f"fixed {check}: missing from diff.resolved", fixed)

# ledger_pro.go:157 — !Priced or MonthlyUSD<=0 never books (backup-orphans).
priced = ("orphan-alarm", "idle-fsx", "ec2-graviton")
entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") in priced}
if set(booked) != set(priced):
    fail(f"ledger: want {set(priced)} got {set(booked)}", fixed)
for check, e in booked.items():
    f = checks[check][1]
    if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (
        f.get("id"),
        f.get("resource"),
        f.get("monthly_usd"),
    ):
        fail(f"ledger mismatch {check}: {e} vs {f}", fixed)
if any(e.get("check") == "backup-orphans" for e in entries):
    fail("ledger must not book backup-orphans (cost-only / unpriced)", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != len(priced):
    fail(f"fixed: ledger must book {len(priced)} priced fixes", fixed)

print(
    "E2E PASS (pro 11-29p): backup-orphans, orphan-alarm, idle-fsx, ec2-graviton"
)
PY
)
