# Sourced by e2e-moto.sh after e2e-pro29r.sh. Checks: idle-cloudhsm,
# idle-dx-connection, idle-osi-pipeline, quiet-api-cache.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29s.XXXXXX)
  p29() { q --region "$region" "$@"; }
  # Direct Connect requires at least 14 days, plus today's partial day.
  scan_pro29s() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 14 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29s'
  partial_tag='Key=costhound-e2e,Value=partial'
  zone="$region"a

  # --- idle-cloudhsm (round_p_pro.go, tail_round_p_pro.go): requires Usage, a
  # cluster ID, and >=1 ACTIVE HSM with an ID. Every active HSM must have its
  # session series listed and read completely, with daily coverage and peak 0.
  # No tag, age, cluster state, or VPC eligibility gate. Pricing needs one
  # CloudHSMv2Usage rate for the cluster's HSM type. A bare VPC/subnet with no
  # NAT, interfaces, flow logs or endpoints does not add a network finding.
  hsm_vpc=$(p29 ec2 create-vpc --cidr-block 10.74.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29s-hsm-vpc},{Key=e2e-fixture,Value=pro29s}]" \
    --query Vpc.VpcId)
  hsm_sub=$(p29 ec2 create-subnet --vpc-id "$hsm_vpc" --cidr-block 10.74.1.0/24 --availability-zone "$zone" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29s-hsm-sub},{Key=e2e-fixture,Value=pro29s}]" \
    --query Subnet.SubnetId)
  hsm_cluster=$(p29 cloudhsmv2 create-cluster --hsm-type hsm1.medium --subnet-ids "$hsm_sub" \
    --tag-list "$tag" Key=Name,Value=e2e-pro29s-hsm --query Cluster.ClusterId)
  hsm_id=$(p29 cloudhsmv2 create-hsm --cluster-id "$hsm_cluster" --availability-zone "$zone" \
    --query Hsm.HsmId)

  # --- idle-dx-connection (dx_pro.go): requires Usage.Tail.DX, a connection ID
  # and a classified case. For (b), available, complete state Maximum >=1
  # and daily Minimum sum >=14, no VIF series and absent/0 ingress/egress
  # Bps. With a VIF it is (c) only through 10 kbps; (a) needs down, daily
  # peak 0 and prior up or a 90d LOA; (d) needs requested/pending and a 90d LOA.
  # Other states/evidence are unjudged. No tag, age (for b), LAG or tunnel
  # gate. Moto adds a partner name to 1G ports; the check still selects the
  # dedicated rate with an unverified-hosted note. No other DX checks.
  dx_name=e2e-pro29s-dx
  dx_site=EqDC2
  dx_id=$(p29 directconnect create-connection --connection-name "$dx_name" --location "$dx_site" \
    --bandwidth 1Gbps --tags key=e2e-fixture,value=pro29s --query connectionId)

  # --- idle-osi-pipeline (osi_pro.go): requires Usage, name/ARN and ACTIVE
  # with nonzero CreatedAt and optional LastUpdatedAt <= window start. Every
  # observed signal (PipelineName only) must read complete and zero, with >=1
  # recordsWritten counter covering each requested UTC day. STOPPED is clean;
  # other non-idle states/read gaps are unjudged. No tag or VPC gate. Positive
  # MinUnits and a unique AmazonES IngestionOCU rate price the floor. Use moto's
  # HTTP/stdout config without a VPC or a dependent destination resource.
  osi_name=e2e-pro29s-osi
  osi_arn=$(p29 osis create-pipeline --pipeline-name "$osi_name" --min-units 2 --max-units 4 \
    --pipeline-configuration-body '{"version":"2","e2e-pro29s-osi":{"source":{"http":{"path":"/ingest"}},"sink":[{"stdout":{}}]}}' \
    --tags "$tag" --query Pipeline.PipelineArn)
  # Moto models CREATING -> ACTIVE and STOPPING -> STOPPED with ManagedState.
  wait_osi() {
    local expected=$1 state
    for _ in {1..10}; do
      state=$(p29 osis get-pipeline --pipeline-name "$osi_name" --query Pipeline.Status)
      if [[ $state == "$expected" ]]; then
        return
      fi
      sleep 1
    done
    printf 'OSIS %s stayed in %s, wanted %s\n' "$osi_name" "$state" "$expected" >&2
    return 1
  }
  wait_osi ACTIVE

  # --- quiet-api-cache (apigateway_pro.go): requires Usage, the stage's cache
  # enabled and AVAILABLE (or FLUSH_IN_PROGRESS), a unique normalized API
  # metric name, Updated age >=14d, and a readable zero sum of hits + misses.
  # No tag gate. Enable wildcard method caching to avoid api-cache-unused,
  # which owns caches whose wildcard and all method settings are off. Count
  # >0 selects medium confidence (zero requests would still report, at low).
  api_name=e2e-pro29s-api
  api_stage=e2e-pro29s-cache
  api_id=$(p29 apigateway create-rest-api --name "$api_name" --tags e2e-fixture=pro29s --query id)
  api_root=$(p29 apigateway get-resources --rest-api-id "$api_id" --query 'items[0].id')
  p29 apigateway put-method --rest-api-id "$api_id" --resource-id "$api_root" \
    --http-method GET --authorization-type NONE > /dev/null
  p29 apigateway put-integration --rest-api-id "$api_id" --resource-id "$api_root" \
    --http-method GET --type MOCK > /dev/null
  api_deploy=$(p29 apigateway create-deployment --rest-api-id "$api_id" --description e2e-pro29s-deploy --query id)
  p29 apigateway create-stage --rest-api-id "$api_id" --deployment-id "$api_deploy" \
    --stage-name "$api_stage" --cache-cluster-enabled --cache-cluster-size 0.5 \
    --tags e2e-fixture=pro29s > /dev/null
  p29 apigateway update-stage --rest-api-id "$api_id" --stage-name "$api_stage" \
    --patch-operations 'op=replace,path=/*/*/caching/enabled,value=true' > /dev/null
  api_arn="arn:aws:apigateway:$region::/restapis/$api_id/stages/$api_stage"

  python3 - "$dir" "$hsm_cluster" "$hsm_id" "$dx_id" "$osi_name" "$api_name" "$api_stage" <<'PY'
# All periods are 86400 seconds. HSM (loadProxyDAXMetrics) reads
# [midnight−14d, midnight) Maximum. Plant zero per full UTC day, plus
# today's point so a scan crossing midnight still has 14 full days.
# DX (loadDXMetrics) reads [midnight−14d, now) Maximum and Minimum for
# ConnectionState. Supply one 1 per day and no Bps or VIF series.
# OSIS (loadOSI) reads [midnight−14d, now) Sum for records written. Supply
# one zero per day; other optional Sum/Maximum signals need no plants.
# DX needs today's bucket even just after midnight; OSIS needs it after
# the first hour. Their current-day point is at 00:00 UTC so it's available
# as soon as the partial period opens. Full-day coverage uses noon. Within
# two hours of rollover, seed the next partial bucket too, outside today's read.
# API Gateway (statMetrics) reads [now−14*24h, now) Sum of hits, misses
# and Count. Plant Count only at now−12h, well inside the rolling window.
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

output, hsm_cluster, hsm_id, dx_id, osi_name, api_name, api_stage = sys.argv[1:]
now = datetime.now(timezone.utc)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
noon = midnight + timedelta(hours=12)
utc_days = [noon - timedelta(days=d) for d in range(14, 0, -1)]
utc_days.append(midnight)
partial_days = utc_days.copy()
next_midnight = midnight + timedelta(days=1)
if next_midnight - now <= timedelta(hours=2):
    partial_days.append(next_midnight)


def point(metric, value, at, dims):
    return {
        "MetricName": metric,
        "Value": value,
        "Timestamp": at.isoformat(),
        "Dimensions": [{"Name": k, "Value": v} for k, v in dims],
    }


for name, points in {
    "hsm": [point("HsmSessionCount", 0, at, [("ClusterId", hsm_cluster), ("HsmId", hsm_id)]) for at in utc_days],
    "dx": [point("ConnectionState", 1, at, [("ConnectionId", dx_id)]) for at in partial_days],
    "osi": [point(f"{osi_name}.buffer.recordsWritten.count", 0, at, [("PipelineName", osi_name)]) for at in partial_days],
    "api": [point("Count", 42, now - timedelta(hours=12), [("ApiName", api_name), ("Stage", api_stage)])],
}.items():
    Path(output, f"{name}-0.json").write_text(json.dumps(points))
PY

  p29 cloudwatch put-metric-data --namespace AWS/CloudHSM --metric-data "file://$dir/hsm-0.json"
  p29 cloudwatch put-metric-data --namespace AWS/DX --metric-data "file://$dir/dx-0.json"
  p29 cloudwatch put-metric-data --namespace AWS/OSIS --metric-data "file://$dir/osi-0.json"
  p29 cloudwatch put-metric-data --namespace AWS/ApiGateway --metric-data "file://$dir/api-0.json"

  scan_pro29s before

  p29 cloudhsmv2 tag-resource --resource-id "$hsm_cluster" --tag-list "$partial_tag" > /dev/null
  # Moto uses the ARN itself as the connection ID and tag store identifier.
  p29 directconnect tag-resource --resource-arn "$dx_id" --tags key=costhound-e2e,value=partial > /dev/null
  p29 osis tag-resource --arn "$osi_arn" --tags "$partial_tag" > /dev/null
  p29 apigateway tag-resource --resource-arn "$api_arn" --tags costhound-e2e=partial > /dev/null
  scan_pro29s partial

  # idle-cloudhsm Fix: confirm a backup, delete each HSM, then the cluster.
  # Moto creates the READY backup with the cluster.
  hsm_backup=$(p29 cloudhsmv2 describe-backups --filters "{\"clusterIds\":[\"$hsm_cluster\"]}" \
    --query "Backups[?BackupState=='READY'] | [0].BackupId")
  if [[ -n $hsm_backup && $hsm_backup != None ]]; then
    p29 cloudhsmv2 delete-hsm --cluster-id "$hsm_cluster" --hsm-id "$hsm_id" > /dev/null
    p29 cloudhsmv2 delete-cluster --cluster-id "$hsm_cluster" > /dev/null
  fi

  # idle-dx-connection Fix: delete the port after verifying it has no VIFs.
  p29 directconnect delete-connection --connection-id "$dx_id" > /dev/null

  # idle-osi-pipeline Fix: stop with producers idle and buffers drained.
  p29 osis stop-pipeline --pipeline-name "$osi_name" > /dev/null
  wait_osi STOPPED

  # quiet-api-cache Fix: disable the stage's cache cluster.
  p29 apigateway update-stage --rest-api-id "$api_id" --stage-name "$api_stage" \
    --patch-operations op=replace,path=/cacheClusterEnabled,value=false > /dev/null

  scan_pro29s fixed

  python3 - "$dir" "$region" "$hsm_cluster" "$hsm_id" "$hsm_backup" "$hsm_vpc" "$hsm_sub" \
    "$dx_id" "$dx_name" "$dx_site" "$osi_arn" "$osi_name" "$api_id" "$api_name" "$api_stage" "$api_arn" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    output, region, hsm_cluster, hsm_id, hsm_backup, hsm_vpc, hsm_sub,
    dx_id, dx_name, dx_site, osi_arn, osi_name, api_id, api_name, api_stage, api_arn,
) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# PYMOTO us-east-1 rows, checked 2026-11-30 against the live Price List.
HSM_HOUR = 1.60  # CloudHSM USE1-CloudHSMv2Usage, hsm1.medium
OSI_OCU_HOUR = 0.24  # AmazonES IngestionOCU
# PYMOTO serves no rows for these; the loaders retain their built-in rates.
DX_HOUR = 0.30  # internal/pricing/dx.go, dedicated PayAsYouGo 1G
API_HOUR = 0.02  # internal/pricing/book.go, 0.5 GB cache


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
if hsm_backup in ("", "None"):
    fail(f"missing READY backup before CloudHSM deletion for {hsm_cluster}", fixed)

hsm_arn = f"arn:aws:cloudhsm:{region}:{before['account']}:cluster/{hsm_cluster}"
stage_ref = f"{api_id}/stages/{api_stage}"
checks = {
    "idle-cloudhsm": (hsm_arn, 1 * HSM_HOUR * HOURS, {
        "cluster": hsm_cluster, "arn": hsm_arn, "hsm_type": "hsm1.medium",
        "hsms": "1", "window_days": "14",
    }),
    "idle-dx-connection": (dx_id, DX_HOUR * HOURS, {
        "connection": dx_id, "connection_name": dx_name, "state": "available",
        "bandwidth": "1Gbps", "location": dx_site, "window_days": "14", "dx_case": "b",
    }),
    "idle-osi-pipeline": (osi_arn, 2 * OSI_OCU_HOUR * HOURS, {
        "arn": osi_arn, "min_ocu": "2", "window_days": "14",
    }),
    "quiet-api-cache": (stage_ref, API_HOUR * HOURS, {
        "api": api_id, "stage": api_stage, "cache_size_gb": "0.5",
        "arn": api_arn, "window_days": "14",
    }),
}

originals = {}
resolved = (fixed.get("diff") or {}).get("resolved") or []
for check, (key, amount, facts) in checks.items():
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
        if check == "quiet-api-cache" and (
            finding.get("confidence") != "medium" or "served 42 requests" not in finding["detail"]
        ):
            fail("quiet-api-cache: expected 42 requests and medium confidence", run)
        if check == "idle-dx-connection" and "built-in us-east-1 list price" not in finding["detail"]:
            fail("idle-dx-connection: expected the dedicated 1G fallback rate", run)
    if (again["id"], again["monthly_usd"]) != (orig["id"], orig["monthly_usd"]):
        fail(f"{check}: retagging changed the finding ID or amount", partial)
    if matches(fixed, check, key):
        fail(f"{check}: finding survived its fix", fixed)
    rows = [f for f in resolved if f.get("id") == orig["id"]]
    if len(rows) != 1 or rows[0].get("monthly_usd") != orig["monthly_usd"]:
        fail(f"{check}: expected exactly one matching diff.resolved entry, got {rows}", fixed)

if len(originals) != len(checks):
    fail("before: fixture finding IDs must be distinct", before)

# Check for overlapping findings on the fixture and its supporting resources,
# while allowing other parts' findings in this shared region.
fixture_refs = (
    hsm_cluster, hsm_id, hsm_vpc, hsm_sub, dx_id, dx_name, osi_name, api_id, api_name, api_stage,
)
for run, expected in ((before, set(originals)), (partial, set(originals)), (fixed, set())):
    for f in run.get("findings") or []:
        labels = (f.get("key", ""), f["resource"], *(f.get("facts") or {}).values())
        if f["id"] not in expected and any(ref in label for ref in fixture_refs for label in labels):
            fail(f"unexpected fixture finding {f['check']} for {f['resource']}", run)

if (partial.get("ledger") or {}).get("this_run_fixes", 0) != 0:
    fail("partial: retagging must not book savings", partial)
if (fixed.get("ledger") or {}).get("this_run_fixes", 0) != len(checks):
    fail(f"fixed: ledger must book {len(checks)} priced fixes", fixed)

# Default diff rule (internal/report/diff_pro.go:226) resolves a vanished,
# readable finding that is no longer parked. The ledger books the last seen
# amount, which stays identical across the before and partial scans here.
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

print("E2E PASS (pro 11-29s): idle-cloudhsm, idle-dx-connection, idle-osi-pipeline, quiet-api-cache")
PY
)
