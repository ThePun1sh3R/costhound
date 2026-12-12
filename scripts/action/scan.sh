#!/usr/bin/env bash
# GitHub Action step 2: run one read-only costhound scan, write the JSON
# report to a file (never to the log: it names accounts and resources), set
# the outputs, write the job summary, and exit with costhound's exit code so
# the CI gates (exit 3) fail the job.
# Inputs (env): COSTHOUND_BIN, INPUT_CLOUD, INPUT_ARGS, INPUT_LICENSE,
# INPUT_REPORT, INPUT_SUMMARY. A scan cut by -timeout, a stop signal or an
# expired AWS login, or a Google Cloud scan with a project it could not read
# (the report's "incomplete") also sets incomplete=true and says so in the
# summary.
set -euo pipefail
# bash 3.2 safe (macOS): empty arrays expand with ${a[@]+"${a[@]}"}.

if [ -n "${INPUT_LICENSE:-}" ]; then
  echo "::add-mask::$INPUT_LICENSE"
  export COSTHOUND_LICENSE="$INPUT_LICENSE"
fi
unset INPUT_LICENSE

# Split args on spaces and new lines (no shell parsing, so no injection).
read -r -d '' -a args <<< "${INPUT_ARGS:-}" || true
if [ "${#args[@]}" -gt 0 ] && [[ "${args[0]}" != -* ]]; then
  echo "::error::args must start with a flag (got '${args[0]}'); pick the cloud with the cloud input"
  exit 2
fi
for a in ${args[@]+"${args[@]}"}; do
  if [ "$a" = apply ]; then
    echo "::error::this action only scans: it never runs costhound apply"
    exit 2
  fi
done

case "${INPUT_CLOUD:-aws}" in
  aws) cmd=("$COSTHOUND_BIN") ;;
  azure) cmd=("$COSTHOUND_BIN" azure) ;;
  gcp) cmd=("$COSTHOUND_BIN" gcp) ;;
  *) echo "::error::cloud must be aws, azure or gcp (got '$INPUT_CLOUD')"; exit 2 ;;
esac
cmd+=(${args[@]+"${args[@]}"} -json)

report=${INPUT_REPORT:-costhound-report.json}
mkdir -p "$(dirname "$report")"
set +e
"${cmd[@]}" > "$report"
rc=$?
set -e
echo "costhound exited with code $rc; JSON report: $report"

total=0 count=0 valid= cut=
if command -v jq >/dev/null 2>&1 && jq -e 'type == "object" and has("findings")' "$report" >/dev/null 2>&1; then
  valid=1
  total=$(jq -r '.total_monthly_usd // 0' "$report")
  count=$(jq -r '(.findings // []) | length' "$report")
  # A scan cut by -timeout, a stop signal or an expired AWS login, or a
  # Google Cloud project that could not be read: say so (the totals are
  # partial).
  case "$(jq -r '.incomplete // "" | tostring' "$report")" in
    "") ;;
    timeout) cut="stopped by -timeout" ;;
    interrupted) cut="interrupted by SIGINT or SIGTERM" ;;
    credentials) cut="the AWS login expired" ;;
    unread-project) cut="a project could not be read" ;;
    *) cut="stopped early" ;;
  esac
fi
{
  echo "exit-code=$rc"
  echo "report=$report"
  printf 'total-monthly-usd=%.2f\n' "$total"
  echo "findings=$count"
  if [ -n "$cut" ]; then
    echo "incomplete=true"
  fi
} >> "$GITHUB_OUTPUT"

mode=${INPUT_SUMMARY:-totals}
if [ "$mode" = none ] || [ -z "${GITHUB_STEP_SUMMARY:-}" ]; then
  exit "$rc"
fi

md() { sed 's/|/\\|/g'; }   # keep table cells in their column
{
  if [ -z "$valid" ]; then
    echo "### costhound (${INPUT_CLOUD:-aws}): no report"
    echo
    if command -v jq >/dev/null 2>&1; then
      echo "costhound exited with code $rc before writing a report; the step log says why."
    else
      echo "Exit code $rc. Install jq on this runner for a summary."
    fi
  else
    plan=$(jq -r '.plan // ""' "$report")
    unpriced=$(jq -r '[.findings[] | select(.priced | not)] | length' "$report")
    if [ -n "$cut" ]; then
      printf '### costhound (%s): incomplete scan (%s): $%.2f / month of estimated waste in what was read\n\n' "${INPUT_CLOUD:-aws}" "$cut" "$total"
    else
      printf '### costhound (%s): $%.2f / month of estimated waste\n\n' "${INPUT_CLOUD:-aws}" "$total"
    fi
    echo "$count findings ($unpriced without a price)${plan:+, plan: $plan}, exit code $rc."
    if [ "$count" -gt 0 ]; then
      echo
      echo "| Check | Findings | \$/month |"
      echo "|---|---:|---:|"
      jq -r '.findings | group_by(.check)
        | map({c: .[0].check, n: length, usd: (map(.monthly_usd // 0) | add)})
        | sort_by(-.usd) | .[:15][] | [.c, .n, .usd] | @tsv' "$report" |
        while IFS=$'\t' read -r c n usd; do
          printf '| %s | %s | %.2f |\n' "$(printf '%s' "$c" | md)" "$n" "$usd"
        done
      if [ "$mode" = findings ]; then
        echo
        echo "| \$/month | Region | Resource | Check | Confidence |"
        echo "|---:|---|---|---|---|"
        jq -r '.findings | sort_by(-(.monthly_usd // 0)) | .[:20][]
          | [(.monthly_usd // 0), (.region // ""), (.resource // ""), (.check // ""), (.confidence // "")] | @tsv' "$report" |
          while IFS=$'\t' read -r usd region res check conf; do
            printf '| %.2f | %s | %s | %s | %s |\n' "$usd" "$(printf '%s' "$region" | md)" \
              "$(printf '%s' "$res" | md)" "$(printf '%s' "$check" | md)" "$conf"
          done
      fi
    fi
  fi
} >> "$GITHUB_STEP_SUMMARY"

exit "$rc"
