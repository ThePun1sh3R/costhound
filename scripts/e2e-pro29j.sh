# Sourced by e2e-moto.sh after e2e-pro29i.sh. Pro checks: lambda-errors,
# lambda-timeouts, idle-provisioned-concurrency.
(
  region=us-east-1
  dir=$(mktemp -d .e2e/pro29j.XXXXXX)
  p29() { q --region "$region" "$@"; }
  scan_pro29j() {
    "$BIN" -regions "$region" -license "$KEY" -history-dir "$dir/history" -usage-days 0 \
      -min-usd 0 -no-cost-explorer -ignore-file none -slack-webhook '' -json > "$dir/$1.json" 2> "$dir/$1.err"
  }

  tag='Key=e2e-fixture,Value=pro29j'
  err_fn=e2e-pro29j-errors
  to_fn=e2e-pro29j-timeouts
  pc_fn=e2e-pro29j-pc
  # Its own role (IAM is global): the part must not depend on the free part's e2e-lambda role.
  role=$(p29 iam create-role --role-name e2e-pro29j-role --tags "Key=e2e-fixture,Value=pro29j" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
    --query Role.Arn)
  python3 -c "import zipfile; z=zipfile.ZipFile('$dir/fn.zip','w'); z.writestr('index.py','def handler(e,c): return 1'); z.close()"

  p29 lambda create-function --function-name "$err_fn" --runtime python3.12 --handler index.handler --role "$role" \
    --zip-file "fileb://$dir/fn.zip" --timeout 30 --memory-size 512 --architectures x86_64 --tags "$tag" > /dev/null
  p29 lambda create-function --function-name "$to_fn" --runtime python3.12 --handler index.handler --role "$role" \
    --zip-file "fileb://$dir/fn.zip" --timeout 10 --memory-size 512 --architectures x86_64 --tags "$tag" > /dev/null
  p29 lambda create-function --function-name "$pc_fn" --runtime python3.12 --handler index.handler --role "$role" \
    --zip-file "fileb://$dir/fn.zip" --timeout 30 --memory-size 2048 --architectures x86_64 --tags "$tag" > /dev/null

  pc_qual=$(p29 lambda publish-version --function-name "$pc_fn" --query Version)
  p29 lambda put-provisioned-concurrency-config --function-name "$pc_fn" --qualifier "$pc_qual" \
    --provisioned-concurrent-executions 10 > /dev/null

  python3 - "$dir" "$err_fn" "$to_fn" "$pc_fn" "$pc_qual" <<'PY'
# Metric windows (see internal/inventory/usage.go statMetrics):
# lambdaQueries: [now-max(days,1)*24h, now), period 86400; Duration p90 uses one period = window span (86400 s).
# lambdaRecentQueries: last 3 days, period 86400, Errors Sum (lambda-errors recent gate): the in_win point serves it too.
# pcQueries: ProvisionedConcurrentExecutions Maximum; spillover and PC invocations Sum over the same 1-day tail window.
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import sys

output, err_fn, to_fn, pc_fn, pc_qual = sys.argv[1:]
now = datetime.now(timezone.utc)
in_win = now - timedelta(hours=14)


def point(metric, value, at, fn, resource=None):
    dims = [{"Name": "FunctionName", "Value": fn}]
    if resource is not None:
        dims.append({"Name": "Resource", "Value": resource})
    return {
        "MetricName": metric,
        "Value": value,
        "Timestamp": at.isoformat(),
        "Dimensions": dims,
    }


def write_batches(prefix, points):
    for i in range(0, len(points), 250):
        Path(output, f"{prefix}-{i}.json").write_text(json.dumps(points[i : i + 250]))

errs_pts = [
    point("Errors", 1000000, in_win, err_fn),
    point("Invocations", 10000000, in_win, err_fn),
    # One Duration point feeds both Sum and p90 readers (usage.go); keep p90 low, lean on request charges for upTo>=$5.
    point("Duration", 5000, in_win, err_fn),
    point("ProvisionedConcurrencyInvocations", 0, in_win, err_fn),
]
write_batches("lam-errs", errs_pts)

to_pts = [
    point("Invocations", 500, in_win, to_fn),
    point("Errors", 5, in_win, to_fn),
    point("Duration", 9900, in_win, to_fn),
    point("ProvisionedConcurrencyInvocations", 0, in_win, to_fn),
]
write_batches("lam-to", to_pts)

pc_pts = [
    # No ProvisionedConcurrentExecutions or spillover series for the config: Lambda emits
    # nothing for an idle one, and a listed series for it means it was called
    # (pcIdleProven, internal/checks/pc.go); a complete query with no data reads 0 (usage.go).
    point("ProvisionedConcurrencyInvocations", 0, in_win, pc_fn),
    point("Invocations", 0, in_win, pc_fn),
]
write_batches("lam-pc", pc_pts)
PY

  for batch in "$dir"/lam-errs-*.json "$dir"/lam-to-*.json "$dir"/lam-pc-*.json; do
    p29 cloudwatch put-metric-data --namespace AWS/Lambda --metric-data "file://$batch"
  done

  scan_pro29j before

  for fn in "$err_fn" "$to_fn" "$pc_fn"; do
    arn=$(p29 lambda get-function --function-name "$fn" --query Configuration.FunctionArn)
    p29 lambda tag-resource --resource "$arn" --tags costhound-e2e=partial > /dev/null
  done
  scan_pro29j partial

  # lambda-timeouts Fix: raise timeout above p90 (internal/checks/lambda_timeouts_pro.go).
  p29 lambda update-function-configuration --function-name "$to_fn" --timeout 120 > /dev/null
  # lambda-errors Fix lines are comments only; delete removes the broken function.
  # Ledger: internal/report/ledger_pro.go:144 skips unpriced resolved findings.
  p29 lambda delete-function --function-name "$err_fn" > /dev/null
  # idle-provisioned-concurrency Fix: delete-provisioned-concurrency-config (internal/checks/pc.go).
  p29 lambda delete-provisioned-concurrency-config --function-name "$pc_fn" --qualifier "$pc_qual" > /dev/null

  scan_pro29j fixed

  python3 - "$dir" "$region" "$err_fn" "$to_fn" "$pc_fn" "$pc_qual" <<'PY'
import json
import math
import re
from pathlib import Path
import sys

(output, region, err_fn, to_fn, pc_fn, pc_qual) = sys.argv[1:]
output = Path(output)
before = json.loads((output / "before.json").read_text())
partial = json.loads((output / "partial.json").read_text())
fixed = json.loads((output / "fixed.json").read_text())

HOURS = 730.0
MONTH = HOURS / 24.0
GB_X86 = 0.0000166667
GB_PC_X86 = 0.0000041667
REQ = 0.0000002
ERR_INV = 10000000.0
ERR_SUM = 1000000.0
ERR_DUR_MS = 5000.0
ERR_MEM = 512
TO_INV = 500.0
TO_TIMEOUT = 10
TO_MEM = 512
PC_ALLOC = 10
PC_MEM = 2048
pc_key = f"{pc_fn}:{pc_qual}"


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

share = ERR_SUM / ERR_INV
err_cost = (ERR_DUR_MS / 1000 * ERR_MEM / 1024 * GB_X86 + ERR_INV * REQ) * MONTH
err_upto = share * err_cost
to_lost = 0.1 * TO_INV * MONTH * TO_TIMEOUT * (TO_MEM / 1024) * GB_X86
pc_amt = PC_ALLOC * (PC_MEM / 1024) * HOURS * 3600 * GB_PC_X86

checks = {}

orig_err = one(before, "lambda-errors", err_fn)
checks["lambda-errors"] = (err_fn, orig_err)
if orig_err.get("priced") or orig_err.get("monthly_usd", 0) != 0:
    fail("lambda-errors must be unpriced on the report", before)
if not re.search(rf"about \${err_upto:.2f} a month", orig_err.get("detail") or ""):
    fail(f"lambda-errors detail want ~${err_upto:.2f}, got {orig_err.get('detail')!r}", before)
for k, v in {
    "error_rate": "10%",
    "errors": "1000000",
    "invocations": "10000000",
    "window_days": "1",
}.items():
    if orig_err.get("facts", {}).get(k) != v:
        fail(f"lambda-errors fact {k} want {v!r}", before)

orig_to = one(before, "lambda-timeouts", to_fn)
checks["lambda-timeouts"] = (to_fn, orig_to)
if orig_to.get("priced") or orig_to.get("monthly_usd", 0) != 0:
    fail("lambda-timeouts must be cost-only (unpriced on the report)", before)
if not re.search(rf"at least \${to_lost:.2f} a month", orig_to.get("detail") or ""):
    fail(f"lambda-timeouts detail want ~${to_lost:.2f}, got {orig_to.get('detail')!r}", before)
for k, v in {
    "p90_ms": "9900.0",
    "timeout_seconds": "10",
    "invocations": "500",
    "window_days": "1",
}.items():
    if orig_to.get("facts", {}).get(k) != v:
        fail(f"lambda-timeouts fact {k} want {v!r}", before)

orig_pc = one(before, "idle-provisioned-concurrency", pc_key)
checks["idle-provisioned-concurrency"] = (pc_key, orig_pc)
if not orig_pc.get("priced") or not math.isclose(orig_pc.get("monthly_usd", 0), pc_amt, abs_tol=0.12):
    fail(f"idle-provisioned-concurrency amount want {pc_amt:.4f} got {orig_pc.get('monthly_usd')}", before)
for k, v in {
    "function": pc_fn,
    "qualifier": pc_qual,
    "allocated": "10",
    "peak": "0",
    "window_days": "1",
    "memory_mb": "2048",
    "arch": "x86_64",
}.items():
    if orig_pc.get("facts", {}).get(k) != v:
        fail(f"idle-provisioned-concurrency fact {k} want {v!r}", before)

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

entries = json.loads((output / "history" / before["account"] / "ledger.json").read_text())
booked = {e["check"]: e for e in entries if e.get("check") == "idle-provisioned-concurrency"}
if len(booked) != 1:
    fail(f"ledger: idle-provisioned-concurrency books once; got {booked}", fixed)
e = booked["idle-provisioned-concurrency"]
f = orig_pc
if (e.get("id"), e.get("resource"), e.get("monthly_usd")) != (f.get("id"), f.get("resource"), f.get("monthly_usd")):
    fail(f"ledger mismatch idle-provisioned-concurrency: {e} vs {f}", fixed)
if fixed.get("ledger", {}).get("this_run_fixes", 0) != 1:
    fail("fixed: only priced idle-provisioned-concurrency books (ledger_pro.go:144)", fixed)
if any(e.get("check") in checks for e in entries if e.get("check") != "idle-provisioned-concurrency"):
    fail("fixed: unpriced lambda checks must not book", fixed)

print(
    "E2E PASS (pro 11-29j): lambda-errors, lambda-timeouts, idle-provisioned-concurrency"
)
PY
)