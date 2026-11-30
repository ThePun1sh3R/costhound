# Sourced by e2e-moto.sh after e2e-pro29g.sh. Pro checks: idle-elasticache,
# elasticache-oversized, elasticache-extended-support, elasticache-redis-to-valkey.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29h.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29h() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  idle=e2e-pro29h-idle
  oversize=e2e-pro29h-oversize
  ext=e2e-pro29h-ext
  vk_group=e2e-pro29h-valkey
  tag='Key=e2e-fixture,Value=pro29h'

  p29 elasticache create-cache-cluster --cache-cluster-id "$idle" --engine redis --engine-version 7.1 \
    --cache-node-type cache.t4g.small --num-cache-nodes 1 --tags "$tag" > /dev/null

  p29 elasticache create-replication-group --replication-group-id "$oversize" --replication-group-description e2e \
    --engine redis --engine-version 7.1 --cache-node-type cache.r7g.xlarge --num-cache-clusters 1 --tags "$tag" > /dev/null
  p29 elasticache create-cache-cluster --cache-cluster-id "${oversize}-001" --replication-group-id "$oversize" \
    --engine redis --engine-version 7.1 --cache-node-type cache.r7g.xlarge --num-cache-nodes 1 --tags "$tag" > /dev/null

  p29 elasticache create-replication-group --replication-group-id "$ext" --replication-group-description e2e \
    --engine redis --engine-version 5.0.6 --cache-node-type cache.m5.large --num-cache-clusters 1 --tags "$tag" > /dev/null
  p29 elasticache create-cache-cluster --cache-cluster-id "${ext}-001" --replication-group-id "$ext" \
    --engine redis --engine-version 5.0.6 --cache-node-type cache.m5.large --num-cache-nodes 1 --tags "$tag" > /dev/null

  p29 elasticache create-replication-group --replication-group-id "$vk_group" --replication-group-description e2e \
    --engine redis --engine-version 7.1 --cache-node-type cache.r7g.large --num-cache-clusters 1 --tags "$tag" > /dev/null
  p29 elasticache create-cache-cluster --cache-cluster-id "${vk_group}-001" --replication-group-id "$vk_group" \
    --engine redis --engine-version 7.1 --cache-node-type cache.r7g.large --num-cache-nodes 1 --tags "$tag" > /dev/null

  python3 - "$dir" "$region" "$idle" "$oversize" "${oversize}-001" "$ext" "${ext}-001" "$vk_group" "${vk_group}-001" <<'PY'
# Condition notes (see check code):
# idle-elasticache: 0 command Sum over max(usageDays,1)=1d [now-24h,now) period 86400; reporting CPUUtilization per node.
# elasticache-oversized: busy (commands>0); 30 UTC full days [midnight-30d, midnight); EngineCPU/Bytes/Network peaks; not idle-owned.
# elasticache-extended-support: redis major 4/5/6, Now>=2026-02-01; CacheExtendedPrices.
# elasticache-redis-to-valkey: redis, not idle, not oversized (mem peak blocks step-down on valkey fixture).
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import math
import sys

(output, region, idle, oversize, os_cl, ext, ext_cl, valkey, vk_cl) = sys.argv[1:10]
now = datetime.now(timezone.utc)
end = now.replace(hour=0, minute=0, second=0, microsecond=0)
rs_days = 30
rs_start = end - timedelta(days=rs_days)
# statMetrics idle tail: [now-max(days,1)*24h, now), period 86400 s.
idle_in = now - timedelta(hours=14)
gib = 1 << 30

def point(metric, value, at, cluster, node="0001", **extra):
    dims = [{"Name": "CacheClusterId", "Value": cluster}, {"Name": "CacheNodeId", "Value": node}]
    for k, v in extra.items():
        dims.append({"Name": k, "Value": v})
    return {"MetricName": metric, "Value": value, "Timestamp": at.isoformat(), "Dimensions": dims}

def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i : i + 250]))

def idle_series(cluster):
    pts = []
    pts.append(point("CPUUtilization", 3.0, idle_in, cluster))
    for m in (
        "GetTypeCmds", "SetTypeCmds", "PubSubBasedCmds", "EvalBasedCmds",
        "JsonBasedCmds", "SearchBasedCmds", "KeyBasedCmds", "StreamBasedCmds",
    ):
        pts.append(point(m, 0.0, idle_in, cluster))
    pts.append(point("CurrItems", 0.0, idle_in, cluster))
    return pts

def busy_cmd(cluster):
    pts = [point("GetTypeCmds", 12.0, idle_in, cluster)]
    pts.append(point("CPUUtilization", 12.0, idle_in, cluster))
    return pts

# loadCacheUse: [UTC end-30d, UTC end), period 86400; CPUUtilization+Evictions every day;
# EngineCPUUtilization/BytesUsedForCache/NetworkBytesIn/Out Maximum or Sum; allowance Sums 0.
def rightsize_day(cluster, at, mem_bytes):
    return [
        point("CPUUtilization", 25.0, at, cluster),
        point("EngineCPUUtilization", 12.0, at, cluster),
        point("BytesUsedForCache", mem_bytes, at, cluster),
        point("NetworkBytesIn", 5_000_000, at, cluster),
        point("NetworkBytesOut", 5_000_000, at, cluster),
        point("Evictions", 0.0, at, cluster),
        point("NetworkBandwidthInAllowanceExceeded", 0.0, at, cluster),
        point("NetworkBandwidthOutAllowanceExceeded", 0.0, at, cluster),
        point("NetworkPacketsPerSecondAllowanceExceeded", 0.0, at, cluster),
    ]


idle_pts = idle_series(idle)
idle_pts.extend(busy_cmd(os_cl))
idle_pts.extend(busy_cmd(ext_cl))
idle_pts.extend(busy_cmd(vk_cl))
write_batches("ec-idle", idle_pts)

os_pts = []
day = rs_start
while day < end:
    at = day + timedelta(hours=12)
    os_pts.extend(rightsize_day(os_cl, at, 6.0 * gib))
    day += timedelta(days=1)
write_batches("ec-os", os_pts)

vk_pts = []
day = rs_start
while day < end:
    at = day + timedelta(hours=12)
    vk_pts.extend(rightsize_day(vk_cl, at, 7.0 * gib))
    day += timedelta(days=1)
write_batches("ec-vk", vk_pts)
PY

  for batch in "$dir"/ec-idle-*.json "$dir"/ec-os-*.json "$dir"/ec-vk-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/ElastiCache --metric-data "file://$batch"
  done

  scan_pro29h before

  idle_arn=$(p29 elasticache describe-cache-clusters --cache-cluster-id "$idle" --query 'CacheClusters[0].ARN')
  os_arn=$(p29 elasticache describe-cache-clusters --cache-cluster-id "${oversize}-001" --query 'CacheClusters[0].ARN')
  ext_arn=$(p29 elasticache describe-cache-clusters --cache-cluster-id "${ext}-001" --query 'CacheClusters[0].ARN')
  vk_arn=$(p29 elasticache describe-cache-clusters --cache-cluster-id "${vk_group}-001" --query 'CacheClusters[0].ARN')
  for arn in "$idle_arn" "$os_arn" "$ext_arn" "$vk_arn"; do
    p29 elasticache add-tags-to-resource --resource-name "$arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  done
  scan_pro29h partial

  p29 elasticache delete-cache-cluster --cache-cluster-id "$idle" --final-snapshot-identifier "${idle}-final" > /dev/null

  to_large=cache.r7g.large
  p29 elasticache modify-replication-group --replication-group-id "$oversize" --cache-node-type "$to_large" --apply-immediately > /dev/null

  p29 elasticache modify-replication-group --replication-group-id "$ext" --engine valkey --engine-version 8.0 --apply-immediately > /dev/null

  p29 elasticache modify-replication-group --replication-group-id "$vk_group" --engine valkey --engine-version 7.2 --apply-immediately > /dev/null

  scan_pro29h fixed

  python3 - "$dir" "$region" "$idle" "$oversize" "$ext" "$vk_group" "$to_large" <<'PY'
import json
import math
from pathlib import Path
import sys

(output, region, idle, oversize, ext, valkey, to_large) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# Live Price List us-east-1, checked 2026-11-29 (redis NodeUsage rows + ExtendedSupportYr1_Yr2).
REDIS_T4G_SMALL = 0.0320
REDIS_R7G_XL = 0.4370
REDIS_R7G_LARGE = 0.2190
VALKEY_R7G_LARGE = 0.1752
EXT_M5_SURCHARGE = 0.1250


def fail(msg, run):
    raise AssertionError(
        f"{msg} findings={run.get('findings')} parked={run.get('parked', [])} "
        f"unjudged={run.get('unjudged', [])} skipped={run.get('skipped')}"
    )


def matches(report, check, resource):
    return sorted(
        [f for f in report.get("findings", []) if f["check"] == check and f.get("key", f["resource"]) == resource],
        key=lambda f: f.get("id", f["resource"]),
    )


for run in (before, partial, fixed):
    if run.get("plan") != "team" or run.get("regions") != [region]:
        fail(f"plan/regions: {run.get('plan')} {run.get('regions')}", run)

idle_amt = REDIS_T4G_SMALL * HOURS
os_amt = (REDIS_R7G_XL - REDIS_R7G_LARGE) * HOURS
ext_amt = EXT_M5_SURCHARGE * HOURS
vk_delta = REDIS_R7G_LARGE - VALKEY_R7G_LARGE
vk_amt = math.floor(vk_delta * HOURS * 100 + 0.5) / 100

CHECKS = [
    "idle-elasticache",
    "elasticache-oversized",
    "elasticache-extended-support",
    "elasticache-redis-to-valkey",
]


def find(report, check, resource):
    if check == "idle-elasticache":
        return matches(report, check, resource)
    return [f for f in report.get("findings", []) if f["check"] == check and f["resource"] == resource]


def find_key(report, check, ledger_key):
    if check == "elasticache-extended-support":
        return [f for f in report.get("findings", []) if f["check"] == check and f["resource"] == ledger_key]
    return matches(report, check, ledger_key)


original = {}
ledger_keys = {}
for check, resource, key, amount, facts in (
    ("idle-elasticache", idle, idle, idle_amt, {
        "cache": idle, "engine": "redis", "node_type": "cache.t4g.small", "nodes": "1", "replication_group": "false",
    }),
    ("elasticache-oversized", oversize, None, os_amt, {
        "cache": oversize, "engine": "redis", "node_type": "cache.r7g.xlarge",
        "to_node_type": to_large, "nodes": "1", "window_days": "30",
        "engine_cpu_peak": "12.0", "mem_peak_gib": "6.00", "replication_group": "true",
    }),
    ("elasticache-extended-support", ext, ext, ext_amt, {}),
    ("elasticache-redis-to-valkey", valkey, None, vk_amt, {
        "cache": valkey, "engine": "redis", "engine_version": "7.1",
        "node_type": "cache.r7g.large", "priced_node_type": "cache.r7g.large",
        "nodes": "1", "replication_group": "true",
    }),
):
    got = find(before, check, resource)
    if len(got) != 1:
        fail(f"before {check}: want one finding for {resource!r}", before)
    f = original[check] = got[0]
    ledger_key = f.get("key", f["resource"])
    ledger_keys[check] = ledger_key
    if check in ("elasticache-oversized", "elasticache-redis-to-valkey"):
        facts = {**facts, "arn": ledger_key}
    if not f.get("priced") or not math.isclose(f.get("monthly_usd", 0), amount, abs_tol=0.08):
        fail(f"before {check}: amount want {amount:.4f} got {f.get('monthly_usd')}", before)
    for k, v in facts.items():
        if f.get("facts", {}).get(k) != v:
            fail(f"before {check}: fact {k} want {v!r} got {f.get('facts', {}).get(k)!r}", before)

for check in CHECKS:
    lk = ledger_keys[check]
    if check == "elasticache-extended-support":
        if not find(partial, check, original[check]["resource"]):
            fail(f"partial {check}: finding must remain", partial)
    elif not find_key(partial, check, lk):
        fail(f"partial {check}: finding must remain", partial)
if partial.get("ledger", {}).get("this_run_fixes", 0) != 0:
    fail("partial: must not book", partial)

for check in CHECKS:
    lk = ledger_keys[check]
    if check == "elasticache-extended-support":
        if find(fixed, check, original[check]["resource"]):
            fail(f"fixed {check}: finding must be gone", fixed)
    elif find_key(fixed, check, lk):
        fail(f"fixed {check}: finding must be gone", fixed)

resolved = sorted(fixed.get("diff", {}).get("resolved") or [], key=lambda d: d.get("id", ""))
for check in CHECKS:
    if not any(d.get("id") == original[check].get("id") for d in resolved):
        fail(f"fixed {check}: missing from diff.resolved", fixed)

entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") in CHECKS}
if set(booked) != set(CHECKS):
    fail(f"ledger: want {set(CHECKS)} got {set(booked)}", fixed)
for check in CHECKS:
    e, f = booked[check], original[check]
    if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (f.get("id"), f.get("resource"), f.get("monthly_usd")):
        fail(f"ledger mismatch {check}: {e} vs {f}", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != len(CHECKS):
    fail(f"fixed: ledger must book {len(CHECKS)} fixes", fixed)

engines = fixed.get("cache_group_engines", {}).get(region, {})
if engines.get(valkey) != "valkey":
    fail(f"fixed: cache_group_engines[{valkey!r}] want valkey got {engines.get(valkey)!r}", fixed)

print(
    "E2E PASS (pro 11-29h): idle-elasticache, elasticache-oversized, "
    "elasticache-extended-support, elasticache-redis-to-valkey"
)
PY
)