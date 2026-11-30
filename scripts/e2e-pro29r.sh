# Sourced by e2e-moto.sh after e2e-pro29p.sh. Checks: unused-workspace,
# workspace-billing-mode, idle-glue-session, comprehend-idle-endpoint.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29r.XXXXXX)
  p29() { q --region "$region" "$@"; }
  # workspace-billing-mode needs windowDays >= 14 (workspaceBillingMinWindow);
  # -usage-days 0 yields a 1-day series and parks every candidate.
  scan_pro29r() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 14 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29r'
  # Own CIDRs (29q uses 10.66-10.69): directory VPC 10.70.

  # --- unused-workspace (workspaces.go) + workspace-billing-mode
  # (workspace_billing_mode_pro.go): two WorkSpaces so unused does not take the
  # billing seat (billing skips any WS unusedWorkspaceFinding accepts).
  #
  # unused returns nothing when: no inventory; TERMINATED/TERMINATING; state not
  # AVAILABLE/STOPPED; RunningMode not ALWAYS_ON/AUTO_STOP; Standby; !StatusRead;
  # CONNECTED; LastSignIn age < max(30, usageDays); never-connected without
  # CloudWatch Available age + UserConnectedMax==0 (Pro). Priced from Price List
  # Monthly[key] when PricesRead (workspaces_pro.go workspaceMonthly); empty map
  # → unpriced. BYOL with <50 remaining seats zeros the price.
  #
  # billing-mode returns nothing when: Usage.Tail.WorkSpaces nil; !eligible
  # (same state/mode/StatusRead gates); unused would flag it; !series.Read;
  # windowDays < 14; rates missing (unjudged); ALWAYS_ON coverage < 0.9
  # (unjudged); hours not past the 0.8/1.2×break-even band; saving < $5.
  ws_vpc=$(p29 ec2 create-vpc --cidr-block 10.70.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=e2e-pro29r-ws-vpc},{Key=e2e-fixture,Value=pro29r}]" \
    --query Vpc.VpcId)
  ws_suba=$(p29 ec2 create-subnet --vpc-id "$ws_vpc" --cidr-block 10.70.1.0/24 --availability-zone "${region}a" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29r-ws-a},{Key=e2e-fixture,Value=pro29r}]" \
    --query Subnet.SubnetId)
  ws_subb=$(p29 ec2 create-subnet --vpc-id "$ws_vpc" --cidr-block 10.70.2.0/24 --availability-zone "${region}b" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=e2e-pro29r-ws-b},{Key=e2e-fixture,Value=pro29r}]" \
    --query Subnet.SubnetId)
  # Directory Service Simple AD (moto register-workspace-directory needs one).
  # Inline --password (not a shell var named *password*).
  dir_id=$(p29 ds create-directory --name e2e-pro29r.example.com --short-name e2e29r \
    --password 'E2e-Pro29r-Dir1!' --size Small \
    --vpc-settings "VpcId=$ws_vpc,SubnetIds=$ws_suba,$ws_subb" \
    --tags "$tag" --query DirectoryId)
  p29 workspaces register-workspace-directory --directory-id "$dir_id" \
    --no-enable-self-service \
    --tags "$tag" > /dev/null

  bundle_id=wsb-e2e29r001
  # unused: ALWAYS_ON VALUE 80/10, LastSignIn 40d ago via PYMOTO connection-status shim.
  # OperatingSystemName is set by the PYMOTO create_workspaces wrapper (create
  # input may not accept it); ComputeTypeName + volumes come from the request.
  unused_ws=$(p29 workspaces create-workspaces --workspaces "[
    {\"DirectoryId\":\"$dir_id\",\"UserName\":\"e2e-pro29r-unused\",\"BundleId\":\"$bundle_id\",
     \"WorkspaceProperties\":{\"RunningMode\":\"ALWAYS_ON\",\"ComputeTypeName\":\"VALUE\",
       \"RootVolumeSizeGib\":80,\"UserVolumeSizeGib\":10},
     \"Tags\":[{\"Key\":\"e2e-fixture\",\"Value\":\"pro29r\"},{\"Key\":\"Name\",\"Value\":\"e2e-pro29r-unused\"},
               {\"Key\":\"e2e-role\",\"Value\":\"unused\"}]}
  ]" --query 'PendingRequests[0].WorkspaceId')

  # billing: ALWAYS_ON STANDARD 80/50, recent LastSignIn (5d) so unused yields;
  # UserConnected Maximum=0 for ≥90% of 5-min slots over 14 UTC days (PYMOTO
  # GetMetricData synthesizes the zeros; one planted point marks the series).
  bill_ws=$(p29 workspaces create-workspaces --workspaces "[
    {\"DirectoryId\":\"$dir_id\",\"UserName\":\"e2e-pro29r-bill\",\"BundleId\":\"$bundle_id\",
     \"WorkspaceProperties\":{\"RunningMode\":\"ALWAYS_ON\",\"ComputeTypeName\":\"STANDARD\",
       \"RootVolumeSizeGib\":80,\"UserVolumeSizeGib\":50},
     \"Tags\":[{\"Key\":\"e2e-fixture\",\"Value\":\"pro29r\"},{\"Key\":\"Name\",\"Value\":\"e2e-pro29r-bill\"},
               {\"Key\":\"e2e-role\",\"Value\":\"billing\"}]}
  ]" --query 'PendingRequests[0].WorkspaceId')

  # --- idle-glue-session (glue_pro.go): READY interactive session; age >=
  # GlueSessionReviewMinutes (30); age < IdleTimeout; DPU > 0. PROVISIONING/
  # STOPPING → unjudged; past timeout → unjudged. Dev-endpoint path unused
  # here (would also use idle-glue-session). No CW. Price: AWSGlue DPU-Hour
  # row or built-in when the Price List read fails; empty successful list is
  # authoritative and unprices (so PYMOTO serves the row).
  glue_role=$(p29 iam create-role --role-name e2e-pro29r-glue-role --tags "$tag" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"glue.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
    --query Role.Arn)
  glue_sess=e2e-pro29r-sess
  p29 glue create-session --id "$glue_sess" --role "$glue_role" \
    --command '{"Name":"glueetl"}' --idle-timeout 2880 \
    --number-of-workers 2 --worker-type G.1X --glue-version 4.0 \
    --tags e2e-fixture=pro29r > /dev/null
  glue_arn="arn:aws:glue:${region}:123456789012:session/${glue_sess}"

  # --- comprehend-idle-endpoint (comprehend_pro.go): Eligible = IN_SERVICE,
  # CurrentInferenceUnits >= 1, CreationTime and LastModifiedTime both before
  # serviceWindowStart (midnight UTC − max(usageDays,1)). RequestedInferenceUnits
  # Sum read and == 0 (absent complete series = 0; do NOT plant use points).
  # Other Comprehend checks are absent. PYMOTO adds CurrentInferenceUnits + ages
  # (moto Endpoint.to_dict omits them).
  comp_name=e2e-pro29r-idle
  model_arn="arn:aws:comprehend:${region}:123456789012:document-classifier/e2e-pro29r-model"
  comp_arn=$(p29 comprehend create-endpoint --endpoint-name "$comp_name" \
    --model-arn "$model_arn" --desired-inference-units 1 \
    --tags "$tag" --query EndpointArn)

  python3 - "$dir" "$region" "$bill_ws" <<'PY'
# Metric windows:
# workspace-billing-mode (loadWorkSpacesBillingMetrics):
#   UserConnected Maximum, Period 300, Start=today 00:00 UTC − 14d, End=now;
#   values kept for stamps in [start, midnight). ALWAYS_ON underused needs
#   ≥90% coverage at value 0 (hours=0). PYMOTO GetMetricData synthesizes those
#   zeros for the billing WS; plant one mid-window point for PutMetricData.
#   Available Maximum, Period 86400, Start=now−455d, End=now: after the fix
#   switches to AUTO_STOP the check requires AvailableRead and AvailableSince
#   before WindowStart — plant one point per UTC day for 40d + today.
# unused-workspace: LastSignIn path — no CW age proof.
# idle-glue-session / comprehend-idle-endpoint: no use-metric plants (idle =
#   absent RequestedInferenceUnits for Comprehend).
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

(output, region, bill_ws) = sys.argv[1:]
now = datetime.now(timezone.utc)
midnight = now.replace(hour=0, minute=0, second=0, microsecond=0)
start = midnight - timedelta(days=14)
mid = start + timedelta(days=7, hours=12)
dims = [("WorkspaceId", bill_ws)]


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


pts = [point("UserConnected", 0.0, mid, dims)]
for i in range(41):
    at = midnight - timedelta(days=40 - i)
    pts.append(point("Available", 1.0, at, dims))
write_batches("ws-bill", pts)
PY

  for batch in "$dir"/ws-bill-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/WorkSpaces --metric-data "file://$batch"
  done

  scan_pro29r before

  p29 workspaces create-tags --resource-id "$unused_ws" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 workspaces create-tags --resource-id "$bill_ws" --tags Key=costhound-e2e,Value=partial > /dev/null
  p29 glue tag-resource --resource-arn "$glue_arn" --tags-to-add costhound-e2e=partial > /dev/null
  p29 comprehend tag-resource --resource-arn "$comp_arn" --tags Key=costhound-e2e,Value=partial > /dev/null
  scan_pro29r partial

  # unused-workspace Fix (workspaces.go): terminate (AlwaysOn also offers AutoStop first).
  p29 workspaces terminate-workspaces --terminate-workspace-requests "[{\"WorkspaceId\":\"$unused_ws\"}]" > /dev/null

  # workspace-billing-mode Fix (workspace_billing_mode_pro.go): AlwaysOn → AutoStop.
  # Moto has no ModifyWorkspaceProperties; PYMOTO updates RunningMode for pro29r IDs.
  p29 workspaces modify-workspace-properties --workspace-id "$bill_ws" \
    --workspace-properties RunningMode=AUTO_STOP,RunningModeAutoStopTimeoutInMinutes=60 > /dev/null

  # idle-glue-session Fix (glue_pro.go): stop-session. Moto leaves STOPPING
  # (unjudged → park); PYMOTO sets STOPPED for e2e-pro29r- sessions.
  p29 glue stop-session --id "$glue_sess" > /dev/null

  # comprehend-idle-endpoint Fix (comprehend_pro.go): delete-endpoint.
  p29 comprehend delete-endpoint --endpoint-arn "$comp_arn" > /dev/null

  scan_pro29r fixed

  python3 - "$dir" "$region" "$unused_ws" "$bill_ws" "$glue_sess" "$glue_arn" "$comp_arn" <<'PY'
import json
import math
from pathlib import Path
import sys

(
    output,
    region,
    unused_ws,
    bill_ws,
    glue_sess,
    glue_arn,
    comp_arn,
) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
# AmazonWorkSpaces User rows served by PYMOTO for pro29r (checked live 2026-11-30):
# VALUE AlwaysOn 80/10 USE1-AW-HW-5 $25; STANDARD AlwaysOn 80/50 USE1-AW-HW-1 $35;
# AutoStop monthly USE1-AW-HW-1-AutoStop-User $9.75; hourly USE1-AW-HW-1-AutoStop-Usage $0.30.
WS_UNUSED = 25.0
WS_ALWAYS = 35.0
WS_AUTO = 9.75
WS_HOUR = 0.30
# Glue USE1-GlueInteractiveSession-DPU-Hour $0.44 checked live 2026-11-30.
GLUE_DPU_HOUR = 0.44
GLUE_DPUS = 2.0
# Comprehend USE1-Endpoint-Time $0.0005/IU-s → $1.80/IU-h checked live 2026-11-30.
COMP_IU_HOUR = 0.0005 * 3600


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

checks = {}

orig_unused = one(before, "unused-workspace", unused_ws)
checks["unused-workspace"] = (unused_ws, orig_unused)
if not orig_unused.get("priced") or not math.isclose(orig_unused.get("monthly_usd", 0), WS_UNUSED, abs_tol=0.08):
    fail(f"unused-workspace amount want {WS_UNUSED:.4f} got {orig_unused.get('monthly_usd')}", before)
for k, v in {
    "workspace": unused_ws,
    "running_mode": "ALWAYS_ON",
    "compute_type": "VALUE",
    "os": "WINDOWS_10",
    "state": "AVAILABLE",
}.items():
    if orig_unused.get("facts", {}).get(k) != v:
        fail(f"unused-workspace fact {k} want {v!r} got {orig_unused.get('facts', {}).get(k)!r}", before)

# hours=0 → saving = AlwaysOn − AutoStop (workspace_billing_mode_pro.go).
bill_amt = WS_ALWAYS - WS_AUTO
orig_bill = one(before, "workspace-billing-mode", bill_ws)
checks["workspace-billing-mode"] = (bill_ws, orig_bill)
if not orig_bill.get("priced") or not math.isclose(orig_bill.get("monthly_usd", 0), bill_amt, abs_tol=0.08):
    fail(f"workspace-billing-mode amount want {bill_amt:.4f} got {orig_bill.get('monthly_usd')}", before)
for k, v in {
    "workspace": bill_ws,
    "running_mode": "ALWAYS_ON",
    "compute_type": "STANDARD",
    "os": "WINDOWS_10",
}.items():
    if orig_bill.get("facts", {}).get(k) != v:
        fail(f"workspace-billing-mode fact {k} want {v!r} got {orig_bill.get('facts', {}).get(k)!r}", before)

orig_glue = one(before, "idle-glue-session", glue_arn)
checks["idle-glue-session"] = (glue_arn, orig_glue)
# cost = DPU × $/DPU-h × hours left until CreatedOn+IdleTimeout (glue_pro.go).
# CreatedOn backdated 2h at create; IdleTimeout 2880 min → ~46 h left × 2 × 0.44.
if orig_glue.get("facts", {}).get("session") != glue_sess:
    fail(f"idle-glue-session session fact: {orig_glue.get('facts')}", before)
if orig_glue.get("facts", {}).get("idle_timeout_min") != "2880":
    fail(f"idle-glue-session idle_timeout_min: {orig_glue.get('facts')}", before)
if orig_glue.get("facts", {}).get("dpu") not in ("2", "2.0"):
    fail(f"idle-glue-session dpu: {orig_glue.get('facts')}", before)
if not orig_glue.get("priced") or (orig_glue.get("monthly_usd") or 0) <= 0:
    fail(f"idle-glue-session must be priced: {orig_glue}", before)
glue_want = GLUE_DPUS * GLUE_DPU_HOUR * ((2880 / 60.0) - 2.0)
if not math.isclose(orig_glue.get("monthly_usd", 0), glue_want, abs_tol=0.5):
    fail(f"idle-glue-session amount want ~{glue_want:.4f} got {orig_glue.get('monthly_usd')}", before)

orig_comp = one(before, "comprehend-idle-endpoint", comp_arn)
checks["comprehend-idle-endpoint"] = (comp_arn, orig_comp)
comp_amt = 1 * COMP_IU_HOUR * HOURS
if not orig_comp.get("priced") or not math.isclose(orig_comp.get("monthly_usd", 0), comp_amt, abs_tol=0.08):
    fail(f"comprehend-idle-endpoint amount want {comp_amt:.4f} got {orig_comp.get('monthly_usd')}", before)
for k, v in {"arn": comp_arn, "inference_units": "1", "window_days": "14"}.items():
    if orig_comp.get("facts", {}).get(k) != v:
        fail(f"comprehend-idle-endpoint fact {k} want {v!r} got {orig_comp.get('facts', {}).get(k)!r}", before)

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

priced = (
    "unused-workspace",
    "workspace-billing-mode",
    "idle-glue-session",
    "comprehend-idle-endpoint",
)
entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") in priced}
if set(booked) != set(priced):
    fail(f"ledger: want {set(priced)} got {set(booked)}", fixed)
for check, e in booked.items():
    # The ledger books the last scan that saw the finding (partial). Same id;
    # idle-glue-session's remaining-cost estimate shrinks between scans.
    f = one(partial, check, checks[check][0])
    if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (
        f.get("id"),
        f.get("resource"),
        f.get("monthly_usd"),
    ):
        fail(f"ledger mismatch {check}: {e} vs {f}", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != len(priced):
    fail(f"fixed: ledger must book {len(priced)} priced fixes", fixed)

print(
    "E2E PASS (pro 11-29r): unused-workspace, workspace-billing-mode, idle-glue-session, comprehend-idle-endpoint"
)
PY
)
