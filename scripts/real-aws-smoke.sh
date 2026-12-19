#!/usr/bin/env bash
# Real-AWS smoke test. Plants small, tagged "waste" in an AWS account you own,
# runs costhound, checks it finds each planted resource, then deletes
# everything it created (also when a step fails or you press Ctrl-C) and asks
# AWS to prove nothing billable is left.
#
# Usage: scripts/real-aws-smoke.sh <aws-profile> <account-id> [--stage S]... [--yes]
#        scripts/real-aws-smoke.sh <aws-profile> <account-id> --aged [--yes]
#        scripts/real-aws-smoke.sh <aws-profile> <account-id> --check-aged <run> [--keep-later] [--yes]
#        scripts/real-aws-smoke.sh <aws-profile> <account-id> --cleanup <run> [--yes]
#   --stage S  core (the default), network, compute, data, rds, eks, search or
#              all. Repeat it or use commas: --stage network,data.
#   --yes      create the resources (or SMOKE_CONFIRM=yes). Without it the
#              script prints what it would plant and what that costs, and
#              creates nothing.
#   --aged     plant the six checks in docs/aws-real-coverage.md (Aged run)
#              and leave them running. Copies .e2e/real-undo-<run>.txt and
#              .e2e/real-aged-<run>.txt to SMOKE_RECORD_DIR (default
#              ~/.local/share/costhound-smoke). The plan estimates daily and
#              monthly charges until the four billable resources are removed.
#   --check-aged <run>  scan an earlier --aged plant: <run> is its id
#              (costhound-smoke-N, or just the number) or the plant record's
#              path. Scans unread due checks with one -usage-days per window.
#              Add --keep-later before the final due day to delete only the
#              billable resources proved by this read. Otherwise a successful
#              read cleans up the whole plant. Failed reads keep everything
#              and save their reports with the record. Without --yes it only
#              prints the plan. Both read and cleanup look in SMOKE_RECORD_DIR.
#   --cleanup <run>  finish an earlier run's cleanup (a normal stage run or an
#              --aged plant). <run> is its id (costhound-smoke-1797095101, or
#              just the number) or the path of its .e2e/real-undo-<run>.txt, a
#              file this script wrote: it runs the deletes that file holds.
#              They run in the normal cleanup's order (what is already gone
#              counts as done), then the same proof. The region and the account
#              come from the file. Without --yes it prints every command it
#              would run, in order, and runs none. The file is code (the
#              cleanup runs its commands): each line must be a command this
#              script writes there, or nothing runs (exit 2, naming the line);
#              a file from another account is refused, and one that names no
#              account gets a warning.
# SMOKE_REGION picks the region (default eu-north-1). The account ID guard
# stops the script before it creates or deletes anything when the profile
# points at a different account. Every aws call names the profile and the region.
#
# The AWS session must outlast the run and its cleanup. The plan prints when
# the run starts and how long it may take; an `aws login` session lasts at most
# 12 hours, and the CLI can't tell when it ends (only its refresh token knows,
# and the script reads no secrets): log in fresh before a long run. If the
# session expires anyway, the run stops at the first "session has expired"
# answer, without retrying: it writes what is left to .e2e/real-left-<run>.txt,
# prints how to log in and resume the interrupted read or cleanup, and exits 3.
# Exit codes: 0 pass and clean, 1 a failed check or not clean, 2 bad arguments,
# 3 the session expired (the cleanup is unfinished), 129/130/143 stopped by a signal.
#
# Which checks each stage proves, and why the others can't be proven on a real
# account: docs/aws-real-coverage.md. Build first: make build.
set -euo pipefail
HERE=$PWD
# A closed stdout (a pipe whose reader quit) must not kill the script before
# its cleanup: writes then just fail.
trap '' PIPE
cd "$(dirname "$0")/.."

usage() { sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; }
ALLSTAGES=core,network,compute,data,rds,eks,search
POS=() STAGES="" STAGE_SET="" YES=${SMOKE_CONFIRM:-} CLEANUP_OF="" AGED="" CHECK_AGED="" KEEP_LATER=""
while [ $# -gt 0 ]; do
  case "$1" in
    --stage) [ $# -ge 2 ] || { echo "--stage needs a value" >&2; exit 2; }; STAGE_SET=1; STAGES+=",$2"; shift 2 ;;
    --stage=*) STAGE_SET=1; STAGES+=",${1#*=}"; shift ;;
    --yes) YES=yes; shift ;;
    --aged) AGED=1; shift ;;
    --keep-later) KEEP_LATER=1; shift ;;
    --check-aged | --check-aged=*)
      if [ "$1" = --check-aged ]; then CHECK_AGED=${2:-}; shift; else CHECK_AGED=${1#*=}; fi
      [ -n "$CHECK_AGED" ] || { echo "--check-aged needs a run id or an aged plant file" >&2; exit 2; }
      shift ;;
    --cleanup) [ $# -ge 2 ] || { echo "--cleanup needs a run id or an undo file" >&2; exit 2; }; CLEANUP_OF=$2; shift 2 ;;
    --cleanup=*) CLEANUP_OF=${1#*=}; shift ;;
    -h | --help) usage; exit 0 ;;
    -*) echo "unknown flag $1" >&2; usage >&2; exit 2 ;;
    *) POS+=("$1"); shift ;;
  esac
done
[ ${#POS[@]} -eq 2 ] || { usage >&2; exit 2; }
PROFILE=${POS[0]} EXPECT=${POS[1]}
nmode=0
[ -z "$AGED" ] || nmode=$((nmode + 1))
[ -z "$CHECK_AGED" ] || nmode=$((nmode + 1))
[ -z "$CLEANUP_OF" ] || nmode=$((nmode + 1))
if [ "$nmode" -gt 1 ]; then
  echo "use only one of --aged, --check-aged, --cleanup" >&2
  exit 2
fi
if [ -n "$CLEANUP_OF" ] && [ -n "$STAGE_SET" ]; then
  echo "--cleanup takes no --stage: it deletes what the run's undo file lists" >&2
  exit 2
fi
if [ -n "$AGED$CHECK_AGED" ] && [ -n "$STAGE_SET" ]; then
  echo "--aged / --check-aged take no --stage" >&2
  exit 2
fi
[ -z "$KEEP_LATER" ] || [ -n "$CHECK_AGED" ] || { echo "--keep-later only goes with --check-aged" >&2; exit 2; }
STAGES=${STAGES#,}
if [ -n "$AGED$CHECK_AGED" ]; then
  STAGES=aged
else
  STAGES=${STAGES:-core}
  case ",$STAGES," in *,all,*) STAGES=$ALLSTAGES ;; esac
  for s in ${STAGES//,/ }; do
    case ",$ALLSTAGES," in *",$s,"*) ;; *) echo "unknown stage $s (stages: $ALLSTAGES, all)" >&2; exit 2 ;; esac
  done
fi
has() { case ",$STAGES," in *",$1,"*) return 0 ;; esac; return 1; }
# The day each check is due and the scan window it uses. DynamoDB's dedicated
# metric query covers 90 full UTC days plus today, so it first runs on day 91.
AGED_CHECKS=(quiet-api-cache fargate-oversized quiet-load-balancer idle-provisioned-concurrency orphan-alarm dynamodb-stale-ondemand)
declare -A AGED_DAYS=([quiet-api-cache]=1 [fargate-oversized]=1 [quiet-load-balancer]=1
  [idle-provisioned-concurrency]=1 [orphan-alarm]=30 [dynamodb-stale-ondemand]=91)
AGED_WINDOWS=(1 30 91)
# USD per day, eu-north-1 list prices read from the AWS Price List on 2026-12-13:
# API Gateway 0.5 GB cache $0.020/h; Fargate $0.0445 per vCPU-h and $0.0049 per GB-h
# (0.5 vCPU + 1 GiB); public IPv4 $0.005/h; ALB $0.02394/h (an idle ALB uses ~0 LCU);
# Lambda provisioned concurrency $0.0000044248 per GB-s (128 MB, concurrency 1).
# See docs/aws-real-coverage.md. The Fargate IPv4 surcharge applies only when needed.
AGED_API_CACHE_RATE=0.48
AGED_FARGATE_RATE=0.65
AGED_FARGATE_IPV4_RATE=0.12
AGED_ALB_RATE=0.57
AGED_LAMBDA_PC_RATE=0.05

# ---- the cleanup's lists. A normal run fills them as it creates (track,
# maybe, undo, below); --cleanup fills them from the run's undo file
# (replay_load) before anything runs.
UNDO=() UNDO_LABEL=() MAYBE=() PROBES=() NPROBES=() NOTES=() BYNAME=" " ECS_ROLE_MADE="" FILE_ACCOUNT=""
PRUNE=0
declare -A PRUNE_LABELS=()
# undo_order: the UNDO indexes in the order the cleanup runs them: phases
# 1 1w 2 2w 3 3w 4, each one newest first.
undo_order() {
  local ph i label delete
  for ph in 1 1w 2 2w 3 3w 4; do
    for ((i = ${#UNDO[@]} - 1; i >= 0; i--)); do
      [ "${UNDO[i]%% *}" = "$ph" ] || continue
      if [ "$PRUNE" = 1 ]; then
        delete=$i
        if [[ $ph == *w ]]; then read -r _ _ delete _ <<< "${UNDO[i]}"; fi
        label=${UNDO_LABEL[delete]:-}
        label=${label%%$'\t'*}
        [ -n "${PRUNE_LABELS[${label:-none}]:-}" ] || continue
      fi
      echo "$i"
    done
  done
}
# An undo file is code: the cleanup evals its commands. So --cleanup checks
# every #replay line before it runs anything, and stops (exit 2) at the first
# one that isn't a command this script writes there: a command must start
# with one of the script's own words for its kind, hold no shell syntax outside
# printf %q's backslash escapes, and leave the profile, region and endpoint to
# the script. The words, from the script's undo, track and maybe calls:
#   delete  aws <service> delete-*, terminate-*, release-*, deregister-* or
#           schedule-key-deletion; retrydel <tries> <seconds> (aws ... or
#           del_bucket); del_role, del_bucket, del_waf, del_vault, del_taskdef,
#           stop_backup_job, del_aged_alb
#   wait    after <step> (aws <service> wait ... or waitgone <minutes> <probe>)
#   probe   q <service> describe-*, get-* or list-*
replay_bad() {
  echo "$UNDOFILE line $1: $2. Nothing was run: --cleanup checks every #replay line before it runs any." >&2
  exit 2
}
replay_cmd() { # replay_cmd <line number> <delete|wait|probe> <command>
  local ln=$1 kind=$2 cmd=$3 chk w=() x re='^([A-Za-z0-9%+,./:=@_ -]|\\.)*$'
  # %q writes an empty word as '': the only quotes it may hold.
  chk=" $cmd "
  while [[ $chk == *" '' "* ]]; do chk=${chk//" '' "/" x "}; done
  [[ $chk =~ $re ]] || replay_bad "$ln" "shell syntax outside the script's own quoting (printf %q's backslash escapes): $cmd"
  # shellcheck disable=SC2162 # without -r, read undoes the backslash escapes as eval will
  read -a w <<< "$cmd"
  for x in "${w[@]}"; do
    case "$x" in
      --profile* | --region* | --endpoint-url* | --cli-* | --ca-bundle* | --no-verify-ssl | file://* | fileb://* | http://* | https://*)
        replay_bad "$ln" "$x: the script gives aws the profile and region itself" ;;
    esac
  done
  case "$kind" in
    wait)
      [ "${w[0]:-}" = after ] && [[ ${w[1]:-} =~ ^[0-9]+$ ]] || replay_bad "$ln" "a wait starts with: after <step>"
      w=("${w[@]:2}")
      if [ "${w[0]:-}" = waitgone ] && [[ ${w[1]:-} =~ ^[0-9]+$ ]]; then
        w=("${w[@]:2}") kind=probe
      elif [ "${w[0]:-}" = aws ] && [ "${w[2]:-}" = wait ]; then
        kind=awswait
      else
        replay_bad "$ln" "a wait is aws <service> wait ... or waitgone <minutes> <probe>: $cmd"
      fi
      ;;
    delete)
      if [ "${w[0]:-}" = retrydel ]; then
        [[ ${w[1]:-} =~ ^[0-9]+$ && ${w[2]:-} =~ ^[0-9]+$ ]] || replay_bad "$ln" "retrydel takes <tries> <seconds> first"
        w=("${w[@]:3}")
        case "${w[0]:-}" in aws | del_bucket) ;; *) replay_bad "$ln" "retrydel repeats aws or del_bucket, not ${w[0]:-nothing}" ;; esac
      fi
      ;;
  esac
  case "${w[0]:-}" in aws | q) [[ ${w[1]:-} =~ ^[a-z0-9-]+$ ]] || replay_bad "$ln" "${w[0]} needs a service: $cmd" ;; esac
  case "$kind:${w[0]:-}" in
    delete:aws)
      case "${w[2]:-}" in delete-* | terminate-* | release-* | deregister-* | schedule-key-deletion) ;;
        *) replay_bad "$ln" "aws ${w[1]} ${w[2]:-} is not a delete" ;;
      esac ;;
    delete:del_role | delete:del_bucket | delete:del_waf | delete:del_vault | delete:del_taskdef | delete:stop_backup_job | delete:del_aged_alb | awswait:aws) ;;
    probe:q)
      case "${w[2]:-}" in describe-* | get-* | list-*) ;; *) replay_bad "$ln" "q ${w[1]} ${w[2]:-} is not a read" ;; esac ;;
    *) replay_bad "$ln" "${w[0]:-an empty command} is not one of the script's own $kind commands" ;;
  esac
}
# replay_load: --cleanup rebuilds the run's lists from the #replay lines of its
# undo file, in the order the run made them: the deletes (each wait still
# points at its own delete), the probes, the free notes, the stages and the
# account. A delete by name of what the run was about to make (maybe) is added
# only when the run never tracked that label: that is the create whose answer
# was lost. Every line is checked first (replay_cmd).
replay_load() {
  local line kind rest ph n label h cls cmd i=0 ln=0 s replay
  local -A tracked=() idx=()
  if [ "$#" -gt 0 ]; then replay=$1; else replay=$(cat -- "$UNDOFILE") || exit 2; fi
  while IFS= read -r line; do
    case "$line" in "#replay"$'\t'probe$'\t'*) IFS=$'\t' read -r _ _ _ label _ <<< "$line"; tracked[$label]=1 ;; esac
  done <<< "$replay"
  while IFS= read -r line; do
    ln=$((ln + 1))
    case "$line" in "#replay"$'\t'*) ;; *) continue ;; esac
    line=${line#*$'\t'}
    kind=${line%%$'\t'*}
    rest=${line#*$'\t'}
    case "$kind" in
      stages)
        for s in ${rest//,/ }; do
          case ",$ALLSTAGES,aged," in *",$s,"*) ;; *) replay_bad "$ln" "unknown stage $s" ;; esac
        done
        STAGES=$rest
        ;;
      account)
        [[ $rest =~ ^[0-9]{12}$ ]] || replay_bad "$ln" "an account ID has 12 digits"
        FILE_ACCOUNT=$rest
        ;;
      undo)
        ph=${rest%% *}
        case "$ph" in
          [1-4]) replay_cmd "$ln" delete "${rest#* }" ;;
          [1-3]w)
            replay_cmd "$ln" wait "${rest#* }"
            read -r _ _ n _ <<< "$rest" # "<phase>w after <the delete's index> <wait...>"
            [ -n "${idx[$n]:-}" ] || replay_bad "$ln" "this wait points at delete $n, which isn't there"
            rest="$ph after ${idx[$n]} ${rest#"$ph after $n "}"
            ;;
          *) replay_bad "$ln" "unknown cleanup phase $ph" ;;
        esac
        idx[$i]=${#UNDO[@]}
        i=$((i + 1))
        UNDO+=("$rest")
        ;;
      probe | nprobe)
        IFS=$'\t' read -r cls label h cmd <<< "$rest"
        case "$cls" in billable | free) ;; *) replay_bad "$ln" "a probe is billable or free, not $cls" ;; esac
        replay_cmd "$ln" probe "$cmd"
        if [ "$kind" = nprobe ]; then
          NPROBES+=("$rest")
        else
          [ ${#UNDO[@]} -gt 0 ] || replay_bad "$ln" "a probe before any delete"
          PROBES+=("$rest")
          UNDO_LABEL[${#UNDO[@]} - 1]="$label"$'\t'"$h"
        fi
        ;;
      maybe)
        IFS=$'\t' read -r label h cmd <<< "$rest"
        case "${cmd%% *}" in [1-4]) ;; *) replay_bad "$ln" "unknown cleanup phase ${cmd%% *}" ;; esac
        replay_cmd "$ln" delete "${cmd#* }"
        [ -z "${tracked[$label]:-}" ] || continue
        BYNAME+="${#UNDO[@]} "
        UNDO+=("$cmd")
        UNDO_LABEL[${#UNDO[@]} - 1]="$label"$'\t'"$h"
        ;;
      note) NOTES+=("$rest") ;;
      ecsrole) ECS_ROLE_MADE=1 ;;
      *) replay_bad "$ln" "unknown #replay line ($kind)" ;;
    esac
  done <<< "$replay"
  [ ${#UNDO[@]} -gt 0 ] || { echo "$UNDOFILE lists nothing to delete" >&2; exit 2; }
}

R=${SMOKE_REGION:-eu-north-1}
BIN=bin/costhound
RUN=costhound-smoke-$(date +%s)
UNDOFILE="" AGEDFILE="" AGE=0 LEAVE=0
RECORD_DIR=${SMOKE_RECORD_DIR:-$HOME/.local/share/costhound-smoke}
[[ $RECORD_DIR = /* ]] || RECORD_DIR=$HERE/$RECORD_DIR
declare -A AGED_NEEDLES=() AGED_SKIP=() AGED_READ=()
AGED_DUE=()
# aged_sval <key>: read key=value from the aged plant record (plain text, never eval).
aged_sval() { awk -v key="$1=" 'index($0, key) == 1 { print substr($0, length(key) + 1); exit }' "$AGEDFILE"; }
# The undo file contains delete commands. Only use a record directory the
# current user owns and other users cannot write.
check_record_dir() {
  local mode
  if [ -d "$RECORD_DIR" ] && [ -O "$RECORD_DIR" ] &&
    mode=$(stat -Lc '%a' -- "$RECORD_DIR") && (( (8#$mode & 022) == 0 )); then
    return 0
  fi
  echo "Unsafe record directory $RECORD_DIR: it must be owned by the current user and must not be group- or world-writable" >&2
  exit 2
}
is_run_id() { [[ $1 =~ ^(costhound-smoke-)?[0-9]+$ ]]; }
# resolve_record <undo|aged> <id-or-path>: prefer the durable copy for a run
# ID after checking both copies agree. An explicit path selects one copy.
resolve_record() {
  local kind=$1 arg=$2 path local_file durable_file file=real-$1-costhound-smoke-${2#costhound-smoke-}.txt
  case "$arg" in /*) path=$arg ;; *) path=$HERE/$arg ;; esac
  if is_run_id "$arg"; then
    local_file=$PWD/.e2e/$file durable_file=$RECORD_DIR/$file
    if [ -f "$durable_file" ]; then
      if [ -f "$local_file" ] && ! cmp -s -- "$local_file" "$durable_file"; then
        echo "Record copies differ: $local_file and $durable_file" >&2
        exit 2
      fi
      path=$durable_file
    elif [ "$kind" = undo ]; then
      path=.e2e/$file
    else
      path=$PWD/.e2e/$file
    fi
  fi
  [ -f "$path" ] || { echo "no $kind file for $arg (give the run's id, as in .e2e/real-$kind-<run>.txt, or the file's path)" >&2; exit 2; }
  printf '%s\n' "$path"
}
load_undo() {
  read -r _ _ RUN _ R _ < "$UNDOFILE" || true # "# run costhound-smoke-N in eu-north-1: ..."
  R=${R%:}
  if ! [[ $RUN =~ ^costhound-smoke-[0-9]+$ && $R =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]]; then
    echo "$UNDOFILE doesn't start with a run's header (# run costhound-smoke-<n> in <region>: ...)" >&2
    exit 2
  fi
  if ! grep -q "^#replay"$'\t' "$UNDOFILE"; then
    echo "$UNDOFILE was written before --cleanup existed (it has no #replay lines): delete what it lists with the commands it names" >&2
    exit 2
  fi
  replay_load
}
load_aged() {
  local run planted now line check days needle format
  run=$(aged_sval run) planted=$(aged_sval planted) now=$(date +%s)
  if ! [[ $run =~ ^costhound-smoke-[0-9]+$ && $planted =~ ^[1-9][0-9]{0,11}$ ]] || [ "$planted" -gt "$now" ]; then
    echo "$AGEDFILE has an invalid run id or plant time (an unfinished plant can be deleted with --cleanup)" >&2
    exit 2
  fi
  if is_run_id "$CHECK_AGED"; then resolve_record undo "$run" > /dev/null; fi
  UNDOFILE=$(resolve_record undo "$(dirname "$AGEDFILE")/real-undo-$run.txt")
  load_undo
  if [ "$STAGES" != aged ] || [ "$RUN" != "$run" ] || [ "$R" != "$(aged_sval region)" ] ||
    [ "$FILE_ACCOUNT" != "$EXPECT" ] || [ "$(aged_sval account)" != "$EXPECT" ]; then
    echo "$AGEDFILE and its undo file must describe the same aged run, region and account $EXPECT" >&2
    exit 2
  fi
  format=$(aged_sval format)
  case "$format" in '' | 2) ;; *) echo "$AGEDFILE has an unknown record format" >&2; exit 2 ;; esac
  while IFS= read -r line; do
    case "$line" in
      skip=idle-provisioned-concurrency) AGED_SKIP[idle-provisioned-concurrency]=1; continue ;;
      read=*)
        check=${line#read=}
        if [[ $check =~ ^[a-z][a-z-]+$ ]] && [ -n "${AGED_DAYS[$check]:-}" ]; then
          AGED_READ[$check]=1
          continue
        fi
        echo "$AGEDFILE has an invalid read entry: $check" >&2
        exit 2 ;;
      check=*) ;;
      *) continue ;;
    esac
    IFS='|' read -r check days needle <<< "${line#check=}"
    if ! [[ $check =~ ^[a-z][a-z-]+$ && $needle =~ ^[A-Za-z0-9_:-]+$ ]] ||
      [ "${AGED_DAYS[$check]:-}" != "$days" ] || [ -z "$days" ] || [ -n "${AGED_NEEDLES[$check]:-}" ]; then
      echo "$AGEDFILE has an invalid or duplicate check entry: $check" >&2
      exit 2
    fi
    AGED_NEEDLES[$check]=$needle
  done < "$AGEDFILE"
  AGE=$(((now - planted) / 86400))
  for check in "${AGED_CHECKS[@]}"; do
    if [ -z "$format" ]; then
      case "$check" in quiet-api-cache | fargate-oversized | quiet-load-balancer) continue ;; esac
    fi
    if [ -n "${AGED_SKIP[$check]:-}" ] && [ -z "${AGED_NEEDLES[$check]:-}" ]; then continue; fi
    if [ -z "${AGED_NEEDLES[$check]:-}" ] || [ -n "${AGED_SKIP[$check]:-}" ]; then
      echo "$AGEDFILE has a missing or conflicting entry for $check (delete the incomplete plant with --cleanup)" >&2
      exit 2
    fi
    if [ "$AGE" -ge "${AGED_DAYS[$check]}" ] && [ -z "${AGED_READ[$check]:-}" ]; then AGED_DUE+=("$check"); fi
  done
}
if [ -n "$AGED$CHECK_AGED$CLEANUP_OF" ] && [[ -e $RECORD_DIR || -L $RECORD_DIR ]]; then
  check_record_dir
fi
if [ -n "$CLEANUP_OF" ]; then
  # --cleanup: the run, its region and what it made come from its undo file.
  UNDOFILE=$(resolve_record undo "$CLEANUP_OF")
  load_undo
  [ "$STAGES" != aged ] || AGEDFILE=$(dirname "$UNDOFILE")/real-aged-$RUN.txt
elif [ -n "$CHECK_AGED" ]; then
  # --check-aged: plant record first (days and needles), then the same undo load
  # --cleanup uses, so its deletes and proof run after the scan.
  AGEDFILE=$(resolve_record aged "$CHECK_AGED")
  load_aged
elif [ -n "$AGED" ]; then
  AGEDFILE=.e2e/real-aged-$RUN.txt
fi
SID=${RUN##*-}
# Only the named profile: credentials in the environment would win over it.
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_SECURITY_TOKEN \
  AWS_WEB_IDENTITY_TOKEN_FILE AWS_ROLE_ARN AWS_ROLE_SESSION_NAME \
  AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI \
  AWS_CONTAINER_AUTHORIZATION_TOKEN AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE
# The fix bundle's apply.sh scripts call aws themselves: they get the profile from here.
export AWS_PROFILE=$PROFILE AWS_REGION=$R AWS_DEFAULT_REGION=$R AWS_PAGER=""
aws() { command aws --profile "$PROFILE" --region "$R" "$@"; }
q() { aws "$@" --output text; }
# Ctrl-C, TERM and a closed terminal (HUP) only set STOP; the run stops at the
# next safe point (chk), so a resource that was just created is tracked before
# the cleanup starts. In the cleanup chk does nothing: it runs to the end.
STOP="" CLEANED="" CLEAN_FAIL=""
# expired <error text>: the AWS session ran out (aws login, SSO or a temporary
# key). Every later call fails the same way until the person logs in again, so
# nothing retries it: the run stops at its next chk (exit 3), and the cleanup
# stops at once and says how to finish it (session_over). The mark is a file,
# so a check inside $( ) is seen too.
EXPIREDFILE=""
expired() {
  case "$1" in
    *"session has expired"* | *ExpiredToken* | *"security token included in the request is expired"* | \
      *"Please reauthenticate"* | *"Token has expired"*) ;;
    *) return 1 ;;
  esac
  [ -z "$EXPIREDFILE" ] || : > "$EXPIREDFILE"
}
session_gone() { [ -n "$EXPIREDFILE" ] && [ -e "$EXPIREDFILE" ]; }
chk() {
  [ -z "$CLEANED" ] || return 0
  [ -z "$STOP" ] || exit "$STOP"
  ! session_gone || exit 3
}
# mk <command...>: a create runs to its end even on Ctrl-C, TERM or a closed
# terminal, so what it made is tracked and deleted. Inside $( ) bash resets the
# traps above to the default, and a TERM or HUP to the process group would kill
# that shell while the create finishes, so the ID it prints would be lost: there
# mk (and try) first make that shell ignore them too. The main shell keeps its
# traps, and stops at the next chk.
# It also notes when the last create ended, for the proof (see prove_clean).
MADEFILE=/dev/null
mk() {
  local rc=0
  [ "$BASH_SUBSHELL" -eq 0 ] || trap '' INT TERM HUP
  (trap '' INT TERM HUP; "$@") || rc=$?
  date +%s > "$MADEFILE"
  return $rc
}
log() { chk; printf '\n== [%dm] %s\n' $((SECONDS / 60)) "$*"; }
say() { printf '   %s\n' "$*" >&2; }

# stage | $/hour while it is up | one-off $ | minutes when run alone | what it plants
# (AWS list prices in eu-north-1; the Free plan's credits pay them.)
STAGE_TABLE='core|0.09|0|20|stopped t3.micro, a t2.micro try, 1 GiB disk, snapshot, Elastic IP, log group, ALB, NAT gateway; the fix bundle when the signing key is here
network|0.17|0|35|own VPC: STS (3 zones), KMS and S3 interface endpoints, private NAT gateway, 2 internal Classic LBs, a t3.micro, 2 flow logs; WAF web ACL; Route 53 health check and hosted zone
compute|0.07|0.20|45|t3.micro with gp2 root, gp3 data disk (and io1 where the plan allows), detailed monitoring; Auto Scaling group of one t3.micro; a Lambda function called 110 times, and a failing one called 130 times where the account runs 20 calls at once; Fargate task; AMI
data|0.12|0.05|40|secret, ECR repo, 2 buckets, 3 DynamoDB tables, AWS Backup of a deleted disk, 2 EFS, disabled KMS key, 2 trails, API cache, 120 custom metrics, Redis node, Lightsail IP and disk
rds|0.10|0|75|PostgreSQL 14 db.t3.micro, a db.t4g.micro snapshot then deleted, Multi-AZ db.t4g.micro (after that delete on a two-instance account), a read replica where a third instance is allowed
eks|0.10|0|35|EKS cluster with no nodes in its own VPC
search|0.09|0|55|OpenSearch 2.3 domain on one t3.small.search'

# stage | checks it must find | soft checks (CloudWatch may be late). The
# summary counts these: SMOKE PASS needs every must-find of the chosen stages.
# Left out, because a Free plan account refuses them (they are tried, and found
# when planted, but a refusal is only reported): old-instance-type (core),
# piops-to-gp3 and lambda-errors (compute), idle-rds-replica (rds).
STAGE_CHECKS='core|stopped-instance unattached-ebs old-snapshots idle-ip log-retention idle-load-balancer nat-no-s3-endpoint nat-no-routes|
network|paid-s3-endpoint idle-classic-lb flow-logs-duplicate waf-unused-web-acl r53-unused-health-check empty-hosted-zone|endpoint-extra-zones idle-endpoint idle-nat quiet-classic-lb
compute|ec2-graviton gp2-to-gp3 public-ipv4-in-use ec2-detailed-monitoring spot-candidate-nonprod lambda-timeouts lambda-x86 fargate-x86 unused-ami|idle-ec2 idle-attached-ebs
data|custom-metrics unused-secret ecr-cleanup s3-abort-mpu s3-versions-no-expiry dynamodb-no-autoscaling backup-orphans efs-no-mount-targets disabled-kms-key cloudtrail-duplicate log-ingest lightsail-waste api-cache-unused elasticache-extended-support elasticache-redis-to-valkey|idle-dynamodb dynamodb-table-class idle-efs idle-elasticache
rds|rds-graviton rds-extended-support rds-orphan-snapshot rds-multiaz-nonprod|idle-rds
eks|empty-eks-cluster|
search|opensearch-extended-support|idle-opensearch'
stage_list() { # every check a stage plants, comma-separated
  awk -F'|' -v s="$1" '$1 == s { gsub(/ /, ",", $2); gsub(/ /, ",", $3); print $2 ($3 == "" ? "" : "," $3) }' <<< "$STAGE_CHECKS"
}

print_plan() {
  if [ -n "$AGED" ]; then
    local month_cost
    read -r AGED_DAY_COST month_cost <<< "$(LC_ALL=C awk -v cache="$AGED_API_CACHE_RATE" \
      -v fargate="$AGED_FARGATE_RATE" -v ipv4="$AGED_FARGATE_IPV4_RATE" \
      -v alb="$AGED_ALB_RATE" -v lambda="$AGED_LAMBDA_PC_RATE" \
      'BEGIN { daily = cache + fargate + ipv4 + alb + lambda; printf "%.2f %.2f\n", daily, 30 * daily }')"
    log "plan: --aged in $R (leave running until --check-aged)"
    echo "   It will create and LEAVE RUNNING:"
    echo "   quiet-api-cache              REST API with an enabled 0.5 GB stage cache (due day 1; ~\$$AGED_API_CACHE_RATE/day)"
    echo "   fargate-oversized            one settled 0.5 vCPU/1 GiB task (~\$$AGED_FARGATE_RATE/day plus ~\$$AGED_FARGATE_IPV4_RATE/day if public IPv4 is needed for image pull; due day 1)"
    echo "   quiet-load-balancer          internal ALB, one unused private IP target (due day 1; ~\$$AGED_ALB_RATE/day)"
    echo "   idle-provisioned-concurrency 128 MB Lambda version with concurrency 1, if the quota allows it (due day 1; ~\$$AGED_LAMBDA_PC_RATE/day)"
    echo "   orphan-alarm                 CloudWatch alarm on a gone InstanceId (due day 30; \$0 within the 10 free alarms)"
    echo "   dynamodb-stale-ondemand      empty on-demand DynamoDB table (due day 91; \$0)"
    echo "   Budget about \$$AGED_DAY_COST for day 1 with all four billable resources and public IPv4."
    echo "   If the day-1 read is missed, they keep costing about \$$AGED_DAY_COST/day (\$$month_cost per 30-day month)."
    echo "   Read with --keep-later to stop those charges."
    echo "   Plant and undo records will also be saved in $RECORD_DIR."
    return 0
  fi
  if [ -n "$CHECK_AGED" ]; then
    local check days left
    log "plan: --check-aged of run $RUN in $R (${AGE} whole days old)"
    for check in "${AGED_CHECKS[@]}"; do
      if [ -n "${AGED_SKIP[$check]:-}" ]; then echo "   NOT PLANTED: $check"; continue; fi
      [ -n "${AGED_NEEDLES[$check]:-}" ] || continue
      days=${AGED_DAYS[$check]}
      left=$((days - AGE))
      if [ -n "${AGED_READ[$check]:-}" ]; then
        echo "   ALREADY READ: $check"
      elif [ "$left" -gt 0 ]; then
        echo "   NOT DUE YET: $check (day $days, $left day(s) left)"
      else
        echo "   DUE: $check (day $days, -usage-days $days)"
      fi
    done
    if [ "${#AGED_DUE[@]}" -eq 0 ]; then
      echo "   Nothing due to scan today. Resources stay running."
    elif [ -n "$KEEP_LATER" ] && [ "$AGE" -lt "${AGED_WINDOWS[-1]}" ]; then
      echo "   With --yes it scans the due checks, deletes their billable resources on a pass and keeps the rest planted."
    else
      echo "   With --yes it scans the due checks and cleans up the plant on a pass."
      if [ "$AGE" -lt "${AGED_WINDOWS[-1]}" ]; then echo "   Add --keep-later to preserve the plant for later checks."; fi
      cleanup_plan
    fi
    return 0
  fi
  log "plan: stages $STAGES in $R"
  awk -F'|' -v sel=",$STAGES," '
    BEGIN { printf "   %-8s %7s %8s %5s  %s\n", "stage", "$/hour", "one-off", "min", "what it plants" }
    index(sel, "," $1 ",") { printf "   %-8s %7.2f %8.2f %5d  %s\n", $1, $2, $3, $4, $5; r += $2; o += $3; if ($4 > m) m = $4; n++ }
    END {
      t = m + 5 * (n - 1)
      printf "\n   estimate: about %d minutes and about $%.2f at list price;", t, r * t / 60 + o
      printf " typical worst case about $%.2f (every wait runs long)\n", r * t * 1.8 / 60 + o
    }' <<< "$STAGE_TABLE"
  echo "   Slow stages (rds, eks, search) are created first and waited for last, so they overlap."
  echo "   A hosted zone deleted within 12 hours is free; the Lambda calls usually fit in the Lambda free tier."
}

# cleanup_plan: what --cleanup will run, command by command in the cleanup's
# order, exactly as it evals them, then the proof's reads.
cleanup_plan() {
  local i e l p
  log "cleanup of run $RUN in $R, from $UNDOFILE"
  echo "   It runs these commands, in this order ([n] numbers a step; after n skips a wait when step n's delete failed):"
  for i in $(undo_order); do
    e=${UNDO[i]} l=${UNDO_LABEL[i]:-}
    l=${l%%$'\t'*}
    case "$BYNAME" in *" $i "*) l+="; by name: the run was making it and never tracked it" ;; esac
    printf '   [%d] %s%s\n' "$i" "${e#* }" "${l:+   ($l)}"
  done
  echo "   aws is aws --profile $PROFILE --region $R; q is the same with --output text. retrydel <tries> <seconds> <delete> repeats"
  echo "   a delete until AWS says the resource is gone; waitgone <minutes> <probe> waits until the probe finds nothing;"
  echo "   del_role, del_bucket, del_waf, del_vault, del_taskdef, stop_backup_job and del_aged_alb are the script's own (see its source)."
  echo "   What is already gone counts as done. Then the proof asks AWS (read-only) with these, and sweeps EC2 and the"
  echo "   tag index for anything else tagged $RUN:"
  for e in ${PROBES[@]+"${PROBES[@]}"} ${NPROBES[@]+"${NPROBES[@]}"}; do
    IFS=$'\t' read -r _ _ _ p <<< "$e"
    echo "      $p"
  done
  if [ -z "$FILE_ACCOUNT" ]; then
    echo "   WARNING: $UNDOFILE doesn't name its account (it was made by hand, or before undo files did):"
    echo "   make sure what it lists is account $ACCOUNT's before you add --yes."
  fi
}
# login_cmd: how this profile logs in again.
login_cmd() {
  if [ -n "$(command aws configure get login_session --profile "$PROFILE" 2> /dev/null)" ]; then
    echo "aws login --profile $PROFILE"
  elif [ -n "$(command aws configure get sso_session --profile "$PROFILE" 2> /dev/null)$(command aws configure get sso_start_url --profile "$PROFILE" 2> /dev/null)" ]; then
    echo "aws sso login --profile $PROFILE"
  else
    echo "aws login --profile $PROFILE"
  fi
}
# session_note: the session must outlast the run and its cleanup. Its end can't
# be read without a secret: an aws login session keeps it in its refresh token
# (the CLI shows only the 15-minute key it refreshes from it). So this says when
# the run starts and until when the session must last, instead of refusing.
session_note() {
  local t need until
  if [ -n "$CLEANUP_OF" ]; then
    need=30
  elif [ -n "$CHECK_AGED" ]; then
    need=75 # up to three scans plus the aged plant's cleanup
  elif [ -n "$AGED" ]; then
    need=25 # plant only; left running
  else
    t=$(awk -F'|' -v sel=",$STAGES," 'index(sel, "," $1 ",") { if ($4 > m) m = $4; n++ } END { print m + 5 * (n - 1) }' <<< "$STAGE_TABLE")
    need=$(((t * 18 + 9) / 10 + 30)) # every wait long (as the worst-case cost), and 30 minutes of cleanup
  fi
  until=$(python3 -c 'import sys, time; print(time.strftime("%H:%M", time.localtime(time.time() + int(sys.argv[1]) * 60)))' "$need")
  echo "   session: it is $(date +%H:%M) and this may take about $need minutes, so the AWS session of profile $PROFILE must last until about $until."
  if [ -n "$(command aws configure get login_session --profile "$PROFILE" 2> /dev/null)" ]; then
    echo "   It signs in with aws login: that session lasts at most 12 hours (less if its role allows less), and the CLI can't tell when it ends."
    echo "   Unless you logged in recently, log in fresh first: aws login --profile $PROFILE"
  fi
}

if [ -z "$CLEANUP_OF$AGED$CHECK_AGED" ] || { [ -n "$CHECK_AGED" ] && [ "${#AGED_DUE[@]}" -gt 0 ] && [ "$YES" = yes ]; }; then
  [ -x "$BIN" ] || { echo "build first: make build" >&2; exit 1; }
fi
GUARD_ERR=$(mktemp)
if ! ACCOUNT=$(q sts get-caller-identity --query Account 2> "$GUARD_ERR"); then
  cat "$GUARD_ERR" >&2
  if expired "$(cat "$GUARD_ERR")"; then
    rm -f "$GUARD_ERR"
    echo "the AWS session of profile $PROFILE has expired: log in again ($(login_cmd)), then run this again; nothing was created or deleted" >&2
    exit 3
  fi
  rm -f "$GUARD_ERR"
  exit 1
fi
rm -f "$GUARD_ERR"
if [ "$ACCOUNT" != "$EXPECT" ]; then
  echo "profile $PROFILE is account $ACCOUNT, not $EXPECT: stopping, nothing was created or deleted" >&2
  exit 1
fi
if [ -n "$FILE_ACCOUNT" ] && [ "$FILE_ACCOUNT" != "$ACCOUNT" ]; then
  echo "$UNDOFILE is a run in account $FILE_ACCOUNT, and profile $PROFILE is account $ACCOUNT: stopping, nothing was deleted" >&2
  exit 1
fi
if [ -n "$CLEANUP_OF" ]; then cleanup_plan; else print_plan; fi
if [ -n "$CHECK_AGED" ] && [ "${#AGED_DUE[@]}" -eq 0 ]; then exit 0; fi
session_note
if [ "$YES" != yes ]; then
  echo
  if [ -n "$CLEANUP_OF" ]; then
    echo "Nothing was deleted. To delete these in account $ACCOUNT, run again with --yes (or SMOKE_CONFIRM=yes)."
  elif [ -n "$CHECK_AGED" ]; then
    echo "Nothing was scanned or deleted. To scan and clean up in account $ACCOUNT, run again with --yes (or SMOKE_CONFIRM=yes)."
  else
    echo "Nothing was created. To plant these resources in account $ACCOUNT, run again with --yes (or SMOKE_CONFIRM=yes)."
  fi
  exit 0
fi

mkdir -p .e2e
EXPIREDFILE=.e2e/real-expired-$RUN LEFTFILE=.e2e/real-left-$RUN.txt
if [ -n "$CLEANUP_OF" ] || [ -n "$CHECK_AGED" ]; then
  # An earlier run's undo file is read, never rewritten.
  CLEANLOG=.e2e/real-cleanup-$RUN.log MADEFILE=.e2e/real-lastmade-none.txt
  rm -f "$MADEFILE"
  if [ -n "$CHECK_AGED" ]; then
    echo "== $(date '+%F %T') --check-aged of $RUN (plant $AGEDFILE, undo $UNDOFILE)" >> "$CLEANLOG"
    AGED_SCAN=aged-$RUN-$(date +%s)-$$
    EXPECTS=.e2e/real-expect-$AGED_SCAN.txt RESULTS=.e2e/real-results-$AGED_SCAN.txt
    : > "$EXPECTS"
    : > "$RESULTS"
  else
    echo "== $(date '+%F %T') --cleanup of $RUN from $UNDOFILE" >> "$CLEANLOG"
  fi
else
  EXPECTS=.e2e/real-expect.txt SKIPS=.e2e/real-skips.txt RESULTS=.e2e/real-results.txt FIXRES=.e2e/real-fix.txt CLEANLOG=.e2e/real-cleanup.log
  # The paper trail: every resource this run tracked, and every one it was
  # about to create by name. If the script is killed outright or the session
  # expires, --cleanup <run> replays it (the #replay lines); a person can
  # delete what it lists by hand.
  UNDOFILE=.e2e/real-undo-$RUN.txt MADEFILE=.e2e/real-lastmade.txt
  if [ -n "$AGED" ]; then
    SKIPS=.e2e/real-skips-$RUN.txt CLEANLOG=.e2e/real-cleanup-$RUN.log MADEFILE=.e2e/real-lastmade-$RUN.txt
  fi
  write_undo_header() {
    echo "# run $RUN in $R: what it created (created:) or was about to create (may exist:), with the delete command."
    echo "# Tagged ones: aws --profile $PROFILE --region $R resourcegroupstaggingapi get-resources --tag-filters Key=costhound-smoke,Values=$RUN"
    echo "# Lines starting with #replay are for: scripts/real-aws-smoke.sh $PROFILE $ACCOUNT --cleanup $RUN"
    printf '#replay\tstages\t%s\n' "$STAGES"
    printf '#replay\taccount\t%s\n' "$ACCOUNT"
  }
  if [ -n "$AGED" ]; then
    (umask 077; mkdir -p "$RECORD_DIR")
    check_record_dir
    if [ -e "$RECORD_DIR/${UNDOFILE##*/}" ]; then
      echo "An undo file already exists in $RECORD_DIR for $RUN. Retry in a second." >&2
      exit 2
    fi
    (set -o noclobber; write_undo_header > "$UNDOFILE") || { echo "An undo file already exists at $UNDOFILE. Retry in a second." >&2; exit 2; }
  else
    write_undo_header > "$UNDOFILE"
    : > "$EXPECTS"
    : > "$RESULTS"
    : > "$FIXRES"
    rm -f .e2e/real-seen-u0.txt .e2e/real-seen-u1.txt .e2e/real-report-u0.json .e2e/real-report-u1.json
  fi
  rm -f "$MADEFILE"
  : > "$SKIPS"
  : > "$CLEANLOG"
fi
rm -f "$EXPIREDFILE"
# expect <u0|u1> <check[,another]> <needle>: that scan must show it.
# soft <scan> <check> <needle> <why>: reported as NOT SEEN, not failed, when
# CloudWatch hasn't published what the check needs yet.
# u0 scans with -usage-days 0 (the idle checks judge minutes-old resources),
# u1 with -usage-days 1 (fresh resources are too young for the idle checks,
# so the checks they would take over are judged).
expect() { chk; echo "$1|$2|$3|" >> "$EXPECTS"; }
soft() { chk; echo "$1|$2|$3|$4" >> "$EXPECTS"; }

# ---- create steps that the account may refuse
# A refusal by the account's plan, a quota or the region marks the checks
# SKIPPED with AWS's reason; any other error marks them SKIPPED (ERROR), and
# the run fails. Either way nothing half-made is kept: each resource is
# tracked for cleanup the moment it exists.
# shut_out: the account can't use this service or call here at all.
shut_out() {
  case "$1" in
    # The account's plan says no, whatever the error code.
    *"not eligible"* | *"Free Tier"* | *"free tier"* | *"Free plan"* | *"free plan"* | *"paid plan"* | *"account plan"*) return 0 ;;
    # A bad request is the script's mistake: an error, never a skip.
    *ValidationException* | *InvalidParameter* | *"Invalid type for parameter"* | *"Unknown parameter"* | *"Parameter validation"* | \
      *MalformedPolicy* | *InvalidInput* | *SerializationException* | *InvalidRequest*) return 1 ;;
    # The Free plan refuses a paid-only service, and the account's guardrails
    # refuse other regions, with a service control policy (an AccessDenied or
    # UnauthorizedOperation that says so). Any other denial (a missing IAM
    # permission, a role the script passed wrong) is an error.
    *"service control polic"*) return 0 ;;
    *AccessDenied* | *UnauthorizedOperation* | *"not authorized"* | *"explicit deny"*) return 1 ;;
    *OptInRequired* | *SubscriptionRequired* | *"not available in this region"* | *"not supported in this region"* | *"is not enabled"*) return 0 ;;
  esac
  return 1
}
# refused: the plan, a quota or the region says no; anything else is an error.
refused() {
  shut_out "$1" && return 0
  case "$1" in
    *ValidationException* | *InvalidParameter* | *"Invalid type for parameter"* | *"Unknown parameter"* | *"Parameter validation"* | \
      *MalformedPolicy* | *InvalidInput* | *SerializationException* | *InvalidRequest* | \
      *AccessDenied* | *UnauthorizedOperation* | *"not authorized"* | *"explicit deny"*) return 1 ;;
    *LimitExceeded* | *QuotaExceeded* | *"quota exceeded"* | *UnsupportedOperation* | *"in your requested Availability Zone"*) return 0 ;;
  esac
  return 1
}
try() { # try <checks> <command...>: the command's stdout passes through
  [ "$BASH_SUBSHELL" -eq 0 ] || trap '' INT TERM HUP # inside $( ): see mk
  local checks=$1 err out rc=0
  shift
  chk
  err=$(mktemp)
  case " $* " in
    *" create-"* | *" run-instances "* | *" allocate-"* | *" register-image "* | *" start-backup-job "* | \
      *" mkbucket "* | *" make_role "* | *" flowlog "*) mk "$@" 2> "$err" || rc=$? ;;
    *) "$@" 2> "$err" || rc=$? ;;
  esac
  if [ $rc -eq 0 ]; then rm -f "$err"; return 0; fi
  out=$(tr '\n' ' ' < "$err" | cut -c1-400)
  rm -f "$err"
  expired "$out" || true
  if refused "$out"; then
    echo "plan|$checks|$out" >> "$SKIPS"
    say "SKIPPED (the account's plan, a quota or the region doesn't allow it): $checks: $out"
  else
    echo "error|$checks|$out" >> "$SKIPS"
    say "SKIPPED (ERROR, fails the run): $checks: $out"
  fi
  return 1
}
noplant() { echo "plan|$1|$2" >> "$SKIPS"; say "SKIPPED: $1: $2"; }
exists_err() {
  case "$1" in *AlreadyExists* | *"already exist"* | *"Already exist"* | *ResourceInUse* | *ResourceConflict*) return 0 ;; esac
  return 1
}
# retry <tries> <seconds> <lookup...> -- <create...>: retries a create while
# IAM spreads a new role. When a later try hears "already exists", an earlier
# one went through and only its answer was lost: the lookup finds the resource
# by its run name and prints what the create would have printed.
retry() {
  local n=$1 s=$2 i err look=()
  shift 2
  while [ "$1" != -- ]; do look+=("$1"); shift; done
  shift
  err=$(mktemp)
  for ((i = 1; i <= n; i++)); do
    chk
    if "$@" 2> "$err"; then rm -f "$err"; return 0; fi
    if expired "$(cat "$err")"; then break; fi
    if [ "$i" -gt 1 ] && exists_err "$(cat "$err")"; then
      rm -f "$err"
      echo "# a create's answer was lost and a retry heard \"already exists\": found by its name with: ${look[*]}" >> "$UNDOFILE"
      "${look[@]}"
      return
    fi
    if [ "$i" -lt "$n" ]; then sleep "$s"; fi
  done
  cat "$err" >&2
  rm -f "$err"
  return 1
}
# retry_on <text> <tries> <seconds> <command...>: retries only while the error says <text>.
retry_on() {
  local want=$1 n=$2 s=$3 i err
  shift 3
  err=$(mktemp)
  for ((i = 1; i <= n; i++)); do
    chk
    if "$@" 2> "$err"; then rm -f "$err"; return 0; fi
    if expired "$(cat "$err")"; then break; fi
    grep -qF "$want" "$err" || break
    if [ "$i" -lt "$n" ]; then sleep "$s"; fi
  done
  cat "$err" >&2
  rm -f "$err"
  return 1
}
# ecs_role: ECS services need the account's ECS service-linked role. ECS makes
# it on first use, but a service created right then can't assume it yet; when
# it is missing the run makes it first. It is free, account-wide and other
# things may use it, so it is kept (named with the free leftovers).
ecs_role() {
  local out
  out=$(q iam get-role --role-name AWSServiceRoleForECS --query Role.RoleName 2>&1) && return 0
  case "$out" in *NoSuchEntity*) ;; *) printf '%s\n' "$out" >&2; return 1 ;; esac
  mk aws iam create-service-linked-role --aws-service-name ecs.amazonaws.com > /dev/null || return 1
  echo "# made the ECS service-linked role AWSServiceRoleForECS (free, account-wide; kept on purpose)" >> "$UNDOFILE"
  printf '#replay\tecsrole\n' >> "$UNDOFILE"
  ECS_ROLE_MADE=1
}
# last_line <text>: its last line that isn't blank.
last_line() { printf '%s\n' "$1" | awk 'NF { l = $0 } END { print l }'; }
# is_gone <answer>: AWS says the resource isn't there. Only the answer's last
# line counts: a helper such as del_role may hear "not found" for one of its
# policies and then fail to delete the role itself. A missing command ("command
# not found") never counts.
is_gone() {
  local l
  l=$(last_line "$1")
  case "$l" in *"command not found"*) return 1 ;; esac
  case "$l" in *NotFound* | *NoSuch* | *Nonexistent* | *"Not Found"* | *"not found"* | *"does not exist"*) return 0 ;; esac
  return 1
}
retrydel() { # retrydel <tries> <seconds> <delete command...>: "not found" means done
  local n=$1 s=$2 i out=""
  shift 2
  for ((i = 1; i <= n; i++)); do
    if out=$("$@" 2>&1); then return 0; fi
    is_gone "$out" && return 0
    expired "$out" && break
    [ "$i" -lt "$n" ] && sleep "$s"
  done
  printf '%s\n' "$out" >&2
  return 1
}
waitfor() { # waitfor <minutes> <answer> <command...>: polls every 15 s
  local mins=$1 want=$2 got="" end
  end=$((SECONDS + mins * 60))
  shift 2
  while [ "$SECONDS" -lt "$end" ]; do
    chk
    if got=$("$@" 2>&1); then
      [ "$got" = "$want" ] && return 0
      case "$got" in *[Ff]ailed* | *FAILED* | *ABORTED* | *incompatible*) echo "$*: $got" >&2; return 1 ;; esac
    elif expired "$got"; then
      echo "$*: $got" >&2
      return 1
    fi
    sleep 15
  done
  echo "gave up after $mins minutes waiting for $want; last answer: $got" >&2
  return 1
}

# ---- cleanup bookkeeping
# track <phase> <billable|free> <label> <delete command...> -- <probe command...>
# The delete runs in the cleanup; the probe prints something while the
# resource still exists, and AWS's "not found" once it is gone. Phases run in
# the order 1 1w 2 2w 3 3w 4, each one newest first: instances, databases,
# load balancers, NAT gateways and endpoints (1), their waits (1w), what they
# used (2), subnets and VPCs (3), IAM roles (4). A wait (1w, 2w, 3w) belongs
# to the delete added just before it, and is skipped when that delete failed:
# the proof then reports the resource at once instead of after the wait.
# Each entry is also written to the undo file as a #replay line, so
# --cleanup <run> rebuilds the same lists in another process (replay_load,
# at the top: UNDO and the other lists are set up there).
LASTDEL=0 FAILED=" " DONE=" "
qcmd() { printf '%q ' "$@"; }
undo() {
  local ph=$1 e
  shift
  if [ "${ph%w}" != "$ph" ]; then
    e="$ph after $LASTDEL $(qcmd "$@")"
  else
    e="$ph $(qcmd "$@")"
    LASTDEL=${#UNDO[@]}
  fi
  UNDO+=("$e")
  printf '#replay\tundo\t%s\n' "$e" >> "$UNDOFILE"
}
after() { # after <delete's index> <wait...>
  case "$FAILED" in *" $1 "*) echo "skipped: its delete failed"; return 0 ;; esac
  shift
  if [ "$#" -eq 6 ] && [ "$1 $2 $3 $4 $5" = 'aws ec2 wait instance-terminated --instance-ids' ]; then
    wait_instance_terminated "$6"
  else
    "$@"
  fi
}
wait_instance_terminated() {
  local out rc=0 probe
  out=$(aws ec2 wait instance-terminated --instance-ids "$1" 2>&1) || rc=$?
  [ -z "$out" ] || printf '%s\n' "$out"
  [ "$rc" -ne 0 ] || return 0
  # The waiter can time out without saying the instance is gone. Ask by ID
  # once so cleanup can classify a definite NotFound through already_gone.
  if [[ $(last_line "$out") == *"Waiter InstanceTerminated failed: Max attempts exceeded"* ]] &&
    ! expired "$out" && ! probe=$(q ec2 describe-instances --instance-ids "$1" 2>&1); then
    if expired "$probe" || [[ $(last_line "$probe") == *"(InvalidInstanceID.NotFound)"* ]]; then
      printf '%s\n' "$probe"
    fi
  fi
  return "$rc"
}
track() {
  local ph=$1 cls=$2 label=$3 del=() h e
  shift 3
  while [ $# -gt 0 ] && [ "$1" != -- ]; do del+=("$1"); shift; done
  shift
  undo "$ph" "${del[@]}"
  h=$(hint "${del[@]}")
  printf 'created: %s\t%s\n' "$label" "$h" >> "$UNDOFILE"
  UNDO_LABEL[LASTDEL]="$label"$'\t'"$h"
  e="$cls"$'\t'"$label"$'\t'"$h"$'\t'"$(qcmd "$@")"
  PROBES+=("$e")
  printf '#replay\tprobe\t%s\n' "$e" >> "$UNDOFILE"
}
# maybe <phase> <billable|free> <label> <delete command...> [-- <probe...>]:
# written to the paper trail BEFORE a create whose name is known, so a run
# killed between the create and its track still names it. With a probe, the
# proof also asks AWS by name, for what the tag index can't show: S3 buckets
# and Route 53 (tagged only after their create), Lightsail, IAM. The phase is
# the one its track uses: --cleanup runs a delete by name (not a note) in it
# when the run never tracked that label.
maybe() {
  local ph=$1 cls=$2 label=$3 del=() h e
  shift 3
  while [ $# -gt 0 ] && [ "$1" != -- ]; do del+=("$1"); shift; done
  h=$(hint "${del[@]}")
  printf 'may exist: %s\t%s\n' "$label" "$h" >> "$UNDOFILE"
  if [ "${del[0]}" != note ]; then
    e="$label"$'\t'"$h"$'\t'"$ph $(qcmd "${del[@]}")"
    MAYBE+=("$e")
    printf '#replay\tmaybe\t%s\n' "$e" >> "$UNDOFILE"
  fi
  [ $# -gt 0 ] || return 0
  shift
  e="$cls"$'\t'"$label"$'\t'"$h"$'\t'"$(qcmd "$@")"
  NPROBES+=("$e")
  printf '#replay\tnprobe\t%s\n' "$e" >> "$UNDOFILE"
}
# freenote <text>: a free leftover the proof names (it is kept on purpose).
freenote() {
  NOTES+=("$1")
  printf '#replay\tnote\t%s\n' "$1" >> "$UNDOFILE"
}
# shellcheck disable=SC2016 # del_waf's $(...) is for the person who pastes it
hint() { # the delete command as a person pastes it
  local a="aws --profile $PROFILE --region $R"
  case "$1" in retry | retrydel) shift 3 ;; esac
  case "$1" in
    aws) shift; printf '%s %s' "$a" "$(qcmd "$@")" ;;
    del_role) printf '%s iam detach-role-policy / delete-role-policy for each policy, then %s iam delete-role --role-name %s' "$a" "$a" "$2" ;;
    del_bucket) printf '%s s3 rm s3://%s --recursive; %s s3api delete-bucket --bucket %s (delete old versions first if any)' "$a" "$2" "$a" "$2" ;;
    del_waf) printf '%s wafv2 delete-web-acl --scope REGIONAL --name %s --id %s --lock-token "$(%s wafv2 get-web-acl --scope REGIONAL --name %s --id %s --query LockToken --output text)"' "$a" "$2" "$3" "$a" "$2" "$3" ;;
    del_vault) printf '%s backup delete-recovery-point for each point in vault %s, then %s backup delete-backup-vault --backup-vault-name %s' "$a" "$2" "$a" "$2" ;;
    del_taskdef) printf '%s ecs deregister-task-definition --task-definition %s; %s ecs delete-task-definitions --task-definitions %s' "$a" "$2" "$a" "$2" ;;
    del_aged_alb) printf '%s elbv2 describe-load-balancers --names %s, then delete-load-balancer by ARN' "$a" "$2" ;;
    note) printf '%s %s' "$a" "$2" ;; # note <the rest of the command, as text>
    *) qcmd "$@" ;;
  esac
}
# still_there <probe...>: 0 = there (prints it), 1 = gone, 2 = could not check
still_there() {
  local out
  if out=$("$@" 2>&1); then
    out=$(printf '%s' "$out" | tr -s ' \t\n' ' ')
    out=${out# }
    out=${out% }
    if [ -z "$out" ] || [ "$out" = None ]; then return 1; fi
    printf '%s' "$out"
    return 0
  fi
  is_gone "$out" && return 1
  expired "$out" || true
  printf '%s' "$out" | tail -1
  return 2
}
waitgone() { # waitgone <minutes> <probe...>
  local end=$((SECONDS + $1 * 60)) rc
  shift
  while [ "$SECONDS" -lt "$end" ]; do
    rc=0
    still_there "$@" > /dev/null || rc=$?
    [ $rc -eq 1 ] && return 0
    [ $rc -eq 2 ] && session_gone && return 1
    sleep 15
  done
  return 1
}
del_role() {
  local p
  for p in $(q iam list-attached-role-policies --role-name "$1" --query 'AttachedPolicies[].PolicyArn'); do
    aws iam detach-role-policy --role-name "$1" --policy-arn "$p"
  done
  for p in $(q iam list-role-policies --role-name "$1" --query 'PolicyNames[]'); do
    aws iam delete-role-policy --role-name "$1" --policy-name "$p"
  done
  aws iam delete-role --role-name "$1"
}
del_bucket() { # every object version and delete marker, then the bucket
  local k v
  while IFS=$'\t' read -r k v; do
    [ -n "$k" ] && [ "$k" != None ] && aws s3api delete-object --bucket "$1" --key "$k" --version-id "$v" < /dev/null > /dev/null
  done < <(q s3api list-object-versions --bucket "$1" --query '[Versions[], DeleteMarkers[]][][].[Key, VersionId]')
  aws s3api delete-bucket --bucket "$1"
}
del_waf() {
  local tok
  tok=$(q wafv2 get-web-acl --scope REGIONAL --name "$1" --id "$2" --query LockToken) &&
    aws wafv2 delete-web-acl --scope REGIONAL --name "$1" --id "$2" --lock-token "$tok"
}
del_vault() {
  local p
  for p in $(q backup list-recovery-points-by-backup-vault --backup-vault-name "$1" --query 'RecoveryPoints[].RecoveryPointArn'); do
    aws backup delete-recovery-point --backup-vault-name "$1" --recovery-point-arn "$p"
  done
  retrydel 30 10 aws backup delete-backup-vault --backup-vault-name "$1"
}
# backup_volume <volume> <role ARN>: backs the volume up into vault cs-$SID and
# waits for the job. The role's policy was attached seconds before, and a job
# that runs before IAM has spread it fails at once ("not authorized ... no
# identity-based policy allows"): such a job is started again, up to 5 times.
backup_volume() {
  local arn="arn:aws:ec2:$R:$ACCOUNT:volume/$1" job st msg n
  for n in 1 2 3 4 5; do
    job=$(try backup-orphans retry 6 10 \
      q backup list-backup-jobs --by-resource-arn "$arn" --query "BackupJobs[?State!='FAILED'] | [0].BackupJobId" -- \
      q backup start-backup-job --backup-vault-name "cs-$SID" --iam-role-arn "$2" \
      --resource-arn "$arn" --recovery-point-tags "costhound-smoke=$RUN" --query BackupJobId) || return 1
    undo 1 stop_backup_job "$job"
    waitfor 30 COMPLETED q backup describe-backup-job --backup-job-id "$job" --query State 2> /dev/null && return 0
    st=$(q backup describe-backup-job --backup-job-id "$job" --query State 2> /dev/null) || st="?"
    msg=$(q backup describe-backup-job --backup-job-id "$job" --query StatusMessage 2> /dev/null | tr '\n' ' ' | cut -c1-300) || msg=""
    case "$st:$msg" in
      FAILED:*"not authorized"*"identity-based policy"*)
        if [ "$n" -lt 5 ]; then
          say "backup job $job failed while IAM was still spreading the role's policy; starting another in 30 s"
          sleep 30
          continue
        fi ;;
    esac
    echo "error|backup-orphans|backup job $job is $st: $msg" >> "$SKIPS"
    say "SKIPPED (ERROR, fails the run): backup-orphans: backup job $job is $st: $msg"
    return 1
  done
}
stop_backup_job() { # a job that has finished can't be stopped, and needn't be
  local st
  st=$(q backup describe-backup-job --backup-job-id "$1" --query State) || return 1
  case "$st" in CREATED | PENDING | RUNNING) aws backup stop-backup-job --backup-job-id "$1" ;; esac
}
del_taskdef() {
  aws ecs deregister-task-definition --task-definition "$1" > /dev/null
  aws ecs delete-task-definitions --task-definitions "$1" > /dev/null
}
del_aged_alb() {
  local arn
  arn=$(q elbv2 describe-load-balancers --names "$1" --query 'LoadBalancers[0].LoadBalancerArn') || return
  [ -n "$arn" ] && [ "$arn" != None ] || return 0
  aws elbv2 delete-load-balancer --load-balancer-arn "$arn"
}
own_instance() {
  track 1 billable "instance $1" aws ec2 terminate-instances --instance-ids "$1" -- \
    q ec2 describe-instances --instance-ids "$1" --query "Reservations[].Instances[?State.Name!='terminated'].InstanceId"
  undo 1w aws ec2 wait instance-terminated --instance-ids "$1"
  chk
}
own_volume() {
  track 2 billable "EBS volume $1" retrydel 12 10 aws ec2 delete-volume --volume-id "$1" -- \
    q ec2 describe-volumes --volume-ids "$1" --query 'Volumes[].VolumeId'
}
own_snapshot() {
  track 2 billable "EBS snapshot $1" aws ec2 delete-snapshot --snapshot-id "$1" -- \
    q ec2 describe-snapshots --snapshot-ids "$1" --query 'Snapshots[].SnapshotId'
}
own_eip() {
  track 2 billable "Elastic IP $1" retrydel 12 5 aws ec2 release-address --allocation-id "$1" -- \
    q ec2 describe-addresses --allocation-ids "$1" --query 'Addresses[].AllocationId'
}
own_nat() {
  track 1 billable "NAT gateway $1" aws ec2 delete-nat-gateway --nat-gateway-id "$1" -- \
    q ec2 describe-nat-gateways --nat-gateway-ids "$1" --query "NatGateways[?State!='deleted'].NatGatewayId"
  undo 1w waitgone 10 q ec2 describe-nat-gateways --nat-gateway-ids "$1" --query "NatGateways[?State!='deleted'].NatGatewayId"
}
own_loggroup() {
  track 2 billable "log group $1" aws logs delete-log-group --log-group-name "$1" -- \
    q logs describe-log-groups --log-group-name-prefix "$1" --query "logGroups[?logGroupName=='$1'].logGroupName"
}
own_role() {
  track 4 free "IAM role $1" del_role "$1" -- q iam get-role --role-name "$1" --query Role.RoleName
}
own_vpc() {
  track 3 free "VPC $1" retrydel 40 15 aws ec2 delete-vpc --vpc-id "$1" -- q ec2 describe-vpcs --vpc-ids "$1" --query 'Vpcs[].VpcId'
}
own_subnet() {
  track 3 free "subnet $1" retrydel 40 15 aws ec2 delete-subnet --subnet-id "$1" -- \
    q ec2 describe-subnets --subnet-ids "$1" --query 'Subnets[].SubnetId'
}
own_endpoint() {
  local probe=(q ec2 describe-vpc-endpoints --vpc-endpoint-ids "$1" --query "VpcEndpoints[?State!='deleted' && State!='Deleted'].VpcEndpointId")
  track 1 billable "VPC endpoint $1" aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$1" -- "${probe[@]}"
  undo 1w waitgone 10 "${probe[@]}"
}
own_rds() { # own_rds <phase> <id>
  track "$1" billable "RDS instance $2" retrydel 40 30 aws rds delete-db-instance --db-instance-identifier "$2" --skip-final-snapshot --delete-automated-backups -- \
    q rds describe-db-instances --db-instance-identifier "$2" --query 'DBInstances[].DBInstanceIdentifier'
  undo "$1w" aws rds wait db-instance-deleted --db-instance-identifier "$2"
}
make_role() { # make_role <name> <service principal>: prints the role ARN
  q iam create-role --role-name "$1" --tags "Key=costhound-smoke,Value=$RUN" --query Role.Arn \
    --assume-role-policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"Service\":\"$2\"},\"Action\":\"sts:AssumeRole\"}]}"
}
rand() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }

# cl <line>: the cleanup's output goes to its log first, then to the screen
# when anyone still reads it (a closed pipe or terminal can't stop it).
cl() { printf '%s\n' "$*" >> "$CLEANLOG"; printf '%s\n' "$*" 2> /dev/null || true; }
# already_gone <error text>: a delete that found nothing to delete, or found
# the delete under way (a second cleanup of the same run), is done. As in
# is_gone, only the last line counts, and never a missing command.
already_gone() {
  local l
  is_gone "$1" && return 0
  l=$(last_line "$1")
  case "$l" in *"command not found"*) return 1 ;; *"being deleted"* | *"pending deletion"*) return 0 ;; esac
  return 1
}
aged_record_paths() {
  cl "   plant: $AGEDFILE"
  cl "   undo: $UNDOFILE"
}
aged_paths() {
  local plant undo
  printf -v plant '%q' "$AGEDFILE"
  printf -v undo '%q' "$UNDOFILE"
  aged_record_paths
  cl "   Read due checks: scripts/real-aws-smoke.sh $PROFILE $ACCOUNT --check-aged $plant --keep-later --yes"
  cl "   Delete only:     scripts/real-aws-smoke.sh $PROFILE $ACCOUNT --cleanup $undo --yes"
}
# Keep both copies in sync when the plant record is in one of the two
# standard locations. An explicitly moved record stands on its own.
aged_other_copy() {
  local file=${AGEDFILE##*/} local_file durable_file
  local_file=$PWD/.e2e/$file durable_file=$RECORD_DIR/$file
  if [[ $local_file -ef $durable_file ]]; then return 0; fi
  if [[ $AGEDFILE -ef $durable_file && -f $local_file ]]; then
    printf '%s\n' "$local_file"
  elif [[ $AGEDFILE -ef $local_file && -f $durable_file ]]; then
    printf '%s\n' "$durable_file"
  fi
}
record_aged_read() {
  local tmp other_copy
  tmp=$(mktemp "$AGEDFILE.XXXXXX") || return 1
  if ! { cat "$AGEDFILE" && printf 'read=%s\n' "${AGED_DUE[@]}"; } > "$tmp" ||
    ! mv -f -- "$tmp" "$AGEDFILE"; then
    rm -f -- "$tmp"
    return 1
  fi
  other_copy=$(aged_other_copy)
  [ -z "$other_copy" ] || cp -- "$AGEDFILE" "$other_copy"
}
cleanup() {
  [ -z "$CLEANED" ] || return 0
  CLEANED=1
  if [ "$LEAVE" = 1 ]; then
    cl ""
    cl "== [$((SECONDS / 60))m] LEFT RUNNING on purpose (run $RUN)"
    if [ -n "$AGED" ]; then cl "   Read on day 1 to stop about \$$AGED_DAY_COST/day in estimated charges, then again on days 30 and 91."; fi
    aged_paths
    return 0
  fi
  # Nothing may stop the deletes half-way: Ctrl-C, TERM and a closed terminal
  # are ignored until the proof is done, and the aws calls inherit that.
  trap '' INT TERM HUP
  set +e
  # An expiry seen during the run is asked again: the first delete tells.
  rm -f "$EXPIREDFILE"
  cl ""
  if [ "$PRUNE" = 1 ]; then
    cl "== [$((SECONDS / 60))m] cleanup: deleting billable resources proved by this read (commands and answers: $CLEANLOG)"
  else
    cl "== [$((SECONDS / 60))m] cleanup: deleting everything run $RUN created; Ctrl-C can't stop it (commands and answers: $CLEANLOG)"
  fi
  local i e out other_copy
  out=$(mktemp)
  for i in $(undo_order); do
    e=${UNDO[i]}
    echo "+ ${e#* }" >> "$CLEANLOG"
    if eval "${e#* }" < /dev/null > "$out" 2>&1; then
      cat "$out" >> "$CLEANLOG"
      DONE+="$i "
      continue
    fi
    cat "$out" >> "$CLEANLOG"
    if expired "$(cat "$out")" || session_gone; then
      rm -f "$out"
      session_over
    fi
    if already_gone "$(cat "$out")"; then
      echo "(already gone: done)" >> "$CLEANLOG"
      DONE+="$i "
      continue
    fi
    FAILED+="$i "
    cl "   a cleanup step failed (the proof below says whether anything is left): ${e#* }"
  done
  rm -f "$out"
  prove_clean
  # Drop the plant record after a clean proof, including cleanup-only replay.
  if [ "$PRUNE" = 1 ]; then
    if [ -z "$CLEAN_FAIL" ] && ! record_aged_read; then
      cl "Could not save read progress in $AGEDFILE. Use the saved reports and undo file."
      CLEAN_FAIL=1
    fi
    aged_paths
  elif [ -n "$AGEDFILE" ] && [ -z "$CLEAN_FAIL" ]; then
    other_copy=$(aged_other_copy)
    if ! rm -f -- "$AGEDFILE" ${other_copy:+"$other_copy"}; then CLEAN_FAIL=1; fi
  fi
}
# session_over: the AWS session expired. Every later call would fail the same
# way. Save what remains and the command to resume the interrupted operation.
session_over() {
  local i e n=0 target=$RUN resume action=cleanup
  if [ "$LEAVE" = 1 ] || [ "$PRUNE" = 1 ]; then
    [ "$LEAVE" != 1 ] || action="aged read"
    target=$AGEDFILE
    if is_run_id "$CHECK_AGED"; then target=$CHECK_AGED; fi
    printf -v target '%q' "$target"
    resume="--check-aged $target${KEEP_LATER:+ --keep-later}"
  else
    # A plant record can be in a different directory with its undo file.
    if [ -n "$AGEDFILE" ]; then printf -v target '%q' "$UNDOFILE"; fi
    resume="--cleanup $target"
  fi
  resume="scripts/real-aws-smoke.sh $PROFILE $ACCOUNT $resume --yes"
  {
    echo "# run $RUN in $R: what remained when the $action stopped because the AWS session of profile $PROFILE expired ($(date '+%F %T'))."
    echo "# Log in again, then: $resume"
    for i in $(undo_order); do
      e=${UNDO[i]}
      case "${e%% *}" in *w) continue ;; esac # a wait is no delete
      case "$DONE" in *" $i "*) continue ;; esac
      if [ -n "${UNDO_LABEL[i]:-}" ]; then
        printf 'left: %s\n' "${UNDO_LABEL[i]}"
      else
        printf 'step: %s\n' "${e#* }"
      fi
      n=$((n + 1))
    done
  } > "$LEFTFILE"
  cl ""
  cl "== [$((SECONDS / 60))m] the AWS session of profile $PROFILE has expired: the $action stopped (every call fails until you log in again)"
  if [ "$LEAVE" = 1 ]; then
    cl "   The plant was left running. See $LEFTFILE."
  elif [ $n -gt 0 ]; then
    cl "   $n delete step(s) not done, or not confirmed: $LEFTFILE"
  else
    cl "   every delete ran, but the proof that nothing is left could not ask AWS"
  fi
  if [ "$LEAVE" = 1 ] || [ "$PRUNE" = 1 ]; then
    aged_record_paths
    cl "   Log in again, then run:"
  else
    cl "   Log in again, then finish the cleanup (what is already gone counts as done, then the proof runs):"
  fi
  cl "$(login_cmd)"
  cl "$resume"
  exit 3
}
# tag_index_left <known file>: every ARN the tag index holds for this run, here
# and in us-east-1 (Route 53 lives there), that no tracked resource accounts
# for. EC2's own sweep judges instances, disks, snapshots, IPs, NAT gateways,
# endpoints and AMIs by state; Lightsail is probed by name. Returns 2 when the
# run's region could not be asked.
tag_index_left() {
  local reg out rc arns ret=0
  arns=$(mktemp)
  for reg in "$R" us-east-1; do
    if [ "$reg" = us-east-1 ] && [ "$R" = us-east-1 ]; then continue; fi
    rc=0
    out=$(command aws --profile "$PROFILE" --region "$reg" resourcegroupstaggingapi get-resources \
      --tag-filters "Key=costhound-smoke,Values=$RUN" --query 'ResourceTagMappingList[].ResourceARN' --output text 2>&1 < /dev/null) || rc=$?
    if [ $rc -ne 0 ]; then
      out=$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)
      expired "$out" || true
      if [ "$reg" != "$R" ] && shut_out "$out"; then
        echo "tag index in $reg refused (the Route 53 checks by name cover it): $out" >> "$CLEANLOG"
      else
        printf 'COULD NOT CHECK the tag index in %s: %s\n' "$reg" "$out" >&2
        ret=2
      fi
      continue
    fi
    printf '%s\n' "$out" | tr -s '[:blank:]' '\n' | grep -v '^None$' | grep . >> "$arns" || true
  done
  python3 - "$1" "$arns" << 'PY'
import re, shlex, sys
cli = {"elb": "elasticloadbalancing", "elbv2": "elasticloadbalancing", "s3api": "s3", "efs": "elasticfilesystem", "opensearch": "es"}
# Only the exact IDs and names a tracked or by-name probe asks about count:
# the values of its flags (not --query, --scope and the like) and the names a
# --query compares with ==. Never a word of a label.
skip = {"--query", "--output", "--scope", "--max-items", "--status", "--region", "--profile",
        "--filters", "--filter", "--owners", "--owner-ids", "--policy-arn"}
known = set()
for l in open(sys.argv[1]):
    svc, _, cmd = l.rstrip("\n").partition("\t")
    svc = cli.get(svc, svc)
    try:
        w = shlex.split(cmd)
    except ValueError:
        w = cmd.split()
    vals = [w[i + 1] for i in range(len(w) - 1) if re.fullmatch(r"--[a-z0-9-]+", w[i]) and w[i] not in skip
            and not w[i + 1].startswith(("-", "<")) and w[i + 1] != "aws"]
    vals += [v.rstrip(".") for v in re.findall(r"==\s*'([^']+)'", " ".join(w))]
    known |= {(svc, v) for v in vals if len(v) > 2}
swept = {"instance", "volume", "snapshot", "elastic-ip", "natgateway", "vpc-endpoint", "image"}
for arn in sorted({l.strip() for l in open(sys.argv[2]) if l.strip()}):
    p = arn.split(":", 5)
    if len(p) < 6:
        print(arn)
        continue
    svc, res = p[2], p[5]
    if svc == "lightsail" or svc == "ec2" and re.split(r"[/:]", res)[0] in swept:
        continue
    cands = {arn, res}
    m = re.match(r"/?[^/:]*[/:](.*)", res)
    if m:
        rest = m.group(1)
        cands |= {rest, re.sub(r":\*$", "", rest)} | set(re.split(r"[/:]", rest))
    if svc == "secretsmanager":
        cands.add(re.sub(r"-[A-Za-z0-9]{6}$", "", res.split(":")[-1]))
    if not any((svc, c) in known for c in cands if c):
        print(arn)
PY
  rm -f "$arns"
  return $ret
}
# Asks AWS about everything the run made, three ways: each tracked resource by
# its ID; by name what the tag index can't show (IAM, Lightsail, and Route 53
# and S3 before their tags are on); and everything that carries the run's tag.
# A check that fails proves nothing: it is reported as COULD NOT CHECK, never
# read as clean.
prove_clean() {
  local e cls label h p out rc bill=0 unk=0 aged_left=0 seen=" " known w left tries fresh
  local -A ran=()
  cl ""
  cl "== [$((SECONDS / 60))m] proof: asking AWS whether anything from $RUN is still there"
  known=$(mktemp)
  for e in ${PROBES[@]+"${PROBES[@]}"} ${NPROBES[@]+"${NPROBES[@]}"}; do
    IFS=$'\t' read -r cls label h p <<< "$e"
    read -r -a w <<< "$p"
    printf '%s\t%s\n' "${w[1]:-}" "$p" >> "$known"
  done
  for e in ${PROBES[@]+"${PROBES[@]}"}; do
    IFS=$'\t' read -r cls label h p <<< "$e"
    if [ "$PRUNE" = 1 ] && [ -z "${PRUNE_LABELS[$label]:-}" ]; then continue; fi
    ran[$p]=1
    rc=0
    out=$(eval "still_there $p" < /dev/null) || rc=$?
    case $rc in
      0)
        seen+="$out "
        if [ "$cls" = billable ]; then
          bill=$((bill + 1))
          cl "LEFT BEHIND (billable): $label ($out). Delete it with:"
        else
          if [ -n "$AGEDFILE" ]; then aged_left=$((aged_left + 1)); fi
          cl "left behind (free, costs nothing): $label ($out). Delete it with:"
        fi
        cl "    $h"
        ;;
      2)
        session_gone && session_over
        unk=$((unk + 1))
        cl "COULD NOT CHECK: $label: $out. If it is still there, delete it with:"
        cl "    $h"
        ;;
    esac
  done
  # By name: what a create may have made while its answer was lost.
  for e in ${NPROBES[@]+"${NPROBES[@]}"}; do
    IFS=$'\t' read -r cls label h p <<< "$e"
    if [ "$PRUNE" = 1 ] && [ -z "${PRUNE_LABELS[$label]:-}" ]; then continue; fi
    [ -z "${ran[$p]:-}" ] || continue
    ran[$p]=1
    rc=0
    out=$(eval "still_there $p" < /dev/null) || rc=$?
    case $rc in
      0)
        case "$seen" in *" $out "*) continue ;; esac
        seen+="$out "
        if [ "$cls" = billable ]; then
          bill=$((bill + 1))
          cl "LEFT BEHIND (billable, never tracked): $label ($out). Delete it with:"
        else
          if [ -n "$AGEDFILE" ]; then aged_left=$((aged_left + 1)); fi
          cl "left behind (free, never tracked): $label ($out). Delete it with:"
        fi
        cl "    $h"
        ;;
      2)
        session_gone && session_over
        # The account can't even read this kind of resource: the run can't have made one.
        if shut_out "$out"; then
          echo "check by name refused, so nothing was made: $label: $out" >> "$CLEANLOG"
          continue
        fi
        unk=$((unk + 1))
        cl "COULD NOT CHECK: $label: $out. If it is there, delete it with:"
        cl "    $h"
        ;;
    esac
  done
  # A sweep by tag catches what no step tracked, such as the Auto Scaling group's instance.
  local f="Name=tag:costhound-smoke,Values=$RUN" what cmd id
  while IFS='|' read -r what cmd p; do
    rc=0
    out=$(eval "still_there q $p" < /dev/null) || rc=$?
    if [ $rc -eq 2 ]; then
      session_gone && session_over
      unk=$((unk + 1))
      cl "COULD NOT CHECK the tagged $what: $out"
      continue
    fi
    [ $rc -eq 0 ] || continue
    for id in $out; do
      case "$seen" in *" $id "*) continue ;; esac
      bill=$((bill + 1))
      cl "LEFT BEHIND (billable): $what $id. Delete it with:"
      cl "    aws --profile $PROFILE --region $R $cmd $id"
    done
  done << EOF
instance|ec2 terminate-instances --instance-ids|ec2 describe-instances --filters "$f" Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[].Instances[].InstanceId'
volume|ec2 delete-volume --volume-id|ec2 describe-volumes --filters "$f" --query 'Volumes[].VolumeId'
snapshot|ec2 delete-snapshot --snapshot-id|ec2 describe-snapshots --owner-ids self --filters "$f" --query 'Snapshots[].SnapshotId'
Elastic IP|ec2 release-address --allocation-id|ec2 describe-addresses --filters "$f" --query 'Addresses[].AllocationId'
NAT gateway|ec2 delete-nat-gateway --nat-gateway-id|ec2 describe-nat-gateways --filter "$f" Name=state,Values=pending,available --query 'NatGateways[].NatGatewayId'
VPC endpoint|ec2 delete-vpc-endpoints --vpc-endpoint-ids|ec2 describe-vpc-endpoints --filters "$f" Name=vpc-endpoint-state,Values=pending,available --query 'VpcEndpoints[].VpcEndpointId'
AMI|ec2 deregister-image --image-id|ec2 describe-images --owners self --filters "$f" --query 'Images[].ImageId'
EOF
  # Everything else with the run's tag. The index can lag a delete by a
  # minute or two, so an ARN must still be there on a second and third ask.
  # It can lag a create too: when the last create ended less than 2 minutes
  # ago (a stopped run), an empty first answer is asked again once it is older.
  fresh=$(($(date +%s) - $(cat "$MADEFILE" 2> /dev/null || echo 0)))
  for tries in 1 2 3; do
    rc=0
    left=$(tag_index_left "$known" 2>> "$CLEANLOG") || rc=$?
    session_gone && session_over
    [ "$tries" -lt 3 ] || break
    if [ -n "$left" ]; then
      sleep "${SMOKE_TAG_WAIT:-60}"
    elif [ "$tries" -eq 1 ] && [ "$fresh" -lt 120 ]; then
      echo "the last create ended $fresh s ago: asking the tag index again in $((120 - fresh)) s" >> "$CLEANLOG"
      sleep "${SMOKE_TAG_WAIT:-$((120 - fresh))}"
    else
      break
    fi
  done
  if [ $rc -eq 2 ]; then
    unk=$((unk + 1))
    cl "COULD NOT CHECK the tag index in $R: see $CLEANLOG"
  fi
  for e in $left; do
    bill=$((bill + 1))
    cl "LEFT BEHIND (tagged $RUN, never tracked): $e. Delete it in its service; $UNDOFILE names what the run made."
  done
  rm -f "$known"
  # Free things AWS makes on first use and keeps; they cost nothing.
  local slr=""
  if has core || has network || has aged; then slr+=" AWSServiceRoleForElasticLoadBalancing"; fi
  if has compute; then slr+=" AWSServiceRoleForAutoScaling AWSServiceRoleForECS"; fi
  if has data; then slr+=" AWSServiceRoleForElastiCache AWSServiceRoleForAmazonElasticFileSystem"; fi
  if has rds; then slr+=" AWSServiceRoleForRDS"; fi
  if has eks; then slr+=" AWSServiceRoleForAmazonEKS"; fi
  if has search; then slr+=" AWSServiceRoleForAmazonOpenSearchService"; fi
  [ -z "$slr" ] || NOTES+=("service-linked roles AWS makes on first use, when the account had none yet:$slr")
  [ -z "$ECS_ROLE_MADE" ] || NOTES+=("AWSServiceRoleForECS: this run made it for the Fargate service; kept on purpose (account-wide; other ECS use needs it)")
  if has rds; then NOTES+=("the DB subnet group named default for the default VPC, if RDS made it for this run"); fi
  if has data; then NOTES+=("the cache subnet group named default, if ElastiCache made it for this run"); fi
  for e in ${NOTES[@]+"${NOTES[@]}"}; do cl "free leftover (costs nothing): $e"; done
  if [ "$aged_left" -gt 0 ]; then cl "   $aged_left tracked free resource(s) remain in the aged plant."; fi
  if [ "$bill" -eq 0 ] && [ "$unk" -eq 0 ] && [ "$aged_left" -eq 0 ]; then
    if [ "$PRUNE" = 1 ]; then
      cl "clean: AWS reports no billable resources left from this read"
    else
      cl "clean: AWS reports nothing billable left from $RUN"
    fi
  else
    CLEAN_FAIL=1
    cl "NOT CLEAN: $bill billable leftover(s), $unk could not be checked (commands above; what the run made or was about to make: $UNDOFILE)"
  fi
}
aged_live_undo_matches() {
  local IFS=$'\n'
  [ "$(sed -n $'s/^#replay\tundo\t//p' <<< "$1")" = "${UNDO[*]}" ] &&
    [ "$(sed -n $'s/^#replay\tmaybe\t//p' <<< "$1")" = "${MAYBE[*]}" ]
}
on_exit() {
  local st=$? replay
  if [ -n "$AGED" ] && [ "$LEAVE" = 0 ] && [ -n "${NPROBES[0]:-}" ]; then
    # A failed create may have succeeded without returning an answer. Replay
    # includes its by-name delete as well as the resources we tracked live.
    # Check both kinds of delete against the live lists. Parse the same
    # snapshot in both shells so the validated input cannot change.
    if replay=$(cat -- "$UNDOFILE") && aged_live_undo_matches "$replay" &&
      (UNDO=() UNDO_LABEL=() PROBES=() NPROBES=() NOTES=() BYNAME=" "; replay_load "$replay"); then
      UNDO=() UNDO_LABEL=() PROBES=() NPROBES=() NOTES=() BYNAME=" "
      replay_load "$replay"
    else
      say "Undo replay failed validation; cleaning up with the in-memory lists."
    fi
  fi
  if [ -n "$AGED$CHECK_AGED" ] && [ -z "$CLEANED" ] && session_gone; then session_over; fi
  cleanup
  if [ -n "$CLEAN_FAIL" ] && [ "$st" -eq 0 ]; then st=1; fi
  exit "$st"
}

# ---- --cleanup <run>: the earlier run's cleanup and proof, nothing else (its
# lists were loaded and checked at the top). The EXIT trap is the normal run's:
# cleanup() itself ignores Ctrl-C, TERM and HUP from its first line to the end
# of the proof, and on_exit turns a NOT CLEAN proof into exit 1 on every path.
if [ -n "$CLEANUP_OF" ]; then
  trap on_exit EXIT
  cleanup
  exit 0
fi

# ---- what every stage shares (read-only)
TAGS="{Key=costhound-smoke,Value=$RUN}"
if [ -z "$AGED$CHECK_AGED" ]; then
  AMI=$(q ssm get-parameter --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 --query Parameter.Value)
  read -r ZA ZB ZC <<< "$(q ec2 describe-availability-zones --filters Name=zone-type,Values=availability-zone Name=state,Values=available --query 'sort(AvailabilityZones[].ZoneName)[0:3]')"
  VPC=$(q ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId')
  [ "$VPC" != None ] || VPC=""
  SUB1="" SUB2="" AZ1="$ZA" DSG=""
  if [ -n "$VPC" ]; then
    mapfile -t SUBS < <(q ec2 describe-subnets --filters Name=vpc-id,Values="$VPC" Name=default-for-az,Values=true --query 'sort_by(Subnets,&AvailabilityZone)[].[SubnetId,AvailabilityZone]')
    read -r SUB1 AZ1 <<< "${SUBS[0]:-}"
    read -r SUB2 _ <<< "${SUBS[1]:-}"
    DSG=$(q ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC" Name=group-name,Values=default --query 'SecurityGroups[0].GroupId')
  fi
fi

# Paid checks with a Team key for this account, when the seller's signing key
# is on this machine (it also drives the fix bundle). Without it the default
# build still runs every AWS check.
SIGNKEY=${COSTHOUND_SIGNING_KEY:-$HOME/.config/costhound-seller/signing.key}
KEY="" LIC=() PLAN_WANT=""
if [ -z "$AGED" ] && [ -f "$SIGNKEY" ]; then
  go build -tags pro -o bin/costhound-license ./cmd/costhound-license
  KEY=$(bin/costhound-license issue -key "$SIGNKEY" -plan team -accounts "$ACCOUNT" -id "smoke-$RUN")
  LIC=(-license "$KEY")
  PLAN_WANT=team
fi

trap 'STOP=130' INT
trap 'STOP=143' TERM
trap 'STOP=129' HUP
trap on_exit EXIT
log "account $ACCOUNT, region $R, run $RUN, stages $STAGES"

# ---- core: the original seven, plus nat-no-routes and the fix bundle
CORE_V="" CORE_EIP="" CORE_LB=""
stage_core() {
  local I I2 V2 S LG TG NE N
  log "core: stopped t3.micro with a gp2 disk"
  if I=$(try stopped-instance q ec2 run-instances --image-id "$AMI" --instance-type t3.micro \
    --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeType=gp2,VolumeSize=8,DeleteOnTermination=true}' \
    --tag-specifications "ResourceType=instance,Tags=[$TAGS]" "ResourceType=volume,Tags=[$TAGS]" --query 'Instances[0].InstanceId'); then
    own_instance "$I"
    aws ec2 wait instance-running --instance-ids "$I"
    aws ec2 stop-instances --instance-ids "$I" > /dev/null
    aws ec2 wait instance-stopped --instance-ids "$I"
    expect u1 stopped-instance "$I"
  fi

  log "core: running old-generation t2.micro with a gp2 disk (where the region offers t2)"
  if [ -z "$(q ec2 describe-instance-type-offerings --location-type region --filters Name=instance-type,Values=t2.micro --query 'InstanceTypeOfferings[].InstanceType')" ]; then
    noplant old-instance-type "$R doesn't offer t2.micro"
  elif I2=$(try old-instance-type q ec2 run-instances --image-id "$AMI" --instance-type t2.micro \
    --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeType=gp2,VolumeSize=8,DeleteOnTermination=true}' \
    --tag-specifications "ResourceType=instance,Tags=[$TAGS]" "ResourceType=volume,Tags=[$TAGS]" --query 'Instances[0].InstanceId'); then
    own_instance "$I2"
    aws ec2 wait instance-running --instance-ids "$I2"
    expect u1 old-instance-type "$I2"
    expect u1 gp2-to-gp3 "$(q ec2 describe-volumes --filters Name=attachment.instance-id,Values="$I2" --query 'Volumes[0].VolumeId')"
  fi

  log "core: unattached 1 GiB gp2 volume"
  if CORE_V=$(try unattached-ebs q ec2 create-volume --availability-zone "$AZ1" --size 1 --volume-type gp2 \
    --tag-specifications "ResourceType=volume,Tags=[$TAGS]" --query VolumeId); then
    own_volume "$CORE_V"
    expect u1 unattached-ebs "$CORE_V"
  else CORE_V=""; fi

  log "core: snapshot of a volume that is then deleted"
  if V2=$(try old-snapshots q ec2 create-volume --availability-zone "$AZ1" --size 1 --volume-type gp3 \
    --tag-specifications "ResourceType=volume,Tags=[$TAGS]" --query VolumeId); then
    own_volume "$V2"
    aws ec2 wait volume-available --volume-ids "$V2"
    S=$(mk q ec2 create-snapshot --volume-id "$V2" --tag-specifications "ResourceType=snapshot,Tags=[$TAGS]" --query SnapshotId)
    own_snapshot "$S"
    aws ec2 wait snapshot-completed --snapshot-ids "$S"
    aws ec2 delete-volume --volume-id "$V2"
    expect u1 old-snapshots "$S"
  fi

  log "core: Elastic IP attached to nothing"
  if CORE_EIP=$(try idle-ip q ec2 allocate-address --domain vpc --tag-specifications "ResourceType=elastic-ip,Tags=[$TAGS]" --query AllocationId); then
    own_eip "$CORE_EIP"
    expect u1 idle-ip "$CORE_EIP"
  else CORE_EIP=""; fi

  log "core: log group that never expires"
  LG=/costhound-smoke/$RUN
  maybe 2 billable "log group $LG" aws logs delete-log-group --log-group-name "$LG"
  if try log-retention aws logs create-log-group --log-group-name "$LG" --tags "costhound-smoke=$RUN"; then
    own_loggroup "$LG"
    expect u1 log-retention "$LG"
  fi

  if [ -z "$VPC" ] || [ -z "$SUB2" ]; then
    noplant idle-load-balancer,nat-no-s3-endpoint,nat-no-routes "no default VPC with two subnets in $R"
    return 0
  fi
  log "core: load balancer with an empty target group"
  maybe 1 billable "load balancer cs-$SID" note "elbv2 delete-load-balancer --load-balancer-arn <the ARN that elbv2 describe-load-balancers --names cs-$SID shows>"
  maybe 2 free "target group cs-tg-$SID" note "elbv2 delete-target-group --target-group-arn <the ARN that elbv2 describe-target-groups --names cs-tg-$SID shows>"
  if CORE_LB=$(try idle-load-balancer q elbv2 create-load-balancer --name "cs-$SID" --subnets "$SUB1" "$SUB2" \
    --tags "Key=costhound-smoke,Value=$RUN" --query 'LoadBalancers[0].LoadBalancerArn'); then
    track 1 billable "load balancer cs-$SID" aws elbv2 delete-load-balancer --load-balancer-arn "$CORE_LB" -- \
      q elbv2 describe-load-balancers --load-balancer-arns "$CORE_LB" --query 'LoadBalancers[].LoadBalancerName'
    undo 1w aws elbv2 wait load-balancers-deleted --load-balancer-arns "$CORE_LB"
    TG=$(mk q elbv2 create-target-group --name "cs-tg-$SID" --protocol HTTP --port 80 --vpc-id "$VPC" \
      --tags "Key=costhound-smoke,Value=$RUN" --query 'TargetGroups[0].TargetGroupArn')
    # Right after the load balancer is gone AWS can still call the target group in use.
    track 2 free "target group cs-tg-$SID" retrydel 12 5 aws elbv2 delete-target-group --target-group-arn "$TG" -- \
      q elbv2 describe-target-groups --target-group-arns "$TG" --query 'TargetGroups[].TargetGroupName'
    aws elbv2 create-listener --load-balancer-arn "$CORE_LB" --protocol HTTP --port 80 --default-actions Type=forward,TargetGroupArn="$TG" > /dev/null
    expect u1 idle-load-balancer "cs-$SID"
  else CORE_LB=""; fi

  log "core: NAT gateway that no route uses, in a VPC without the S3 gateway endpoint"
  if [ "$(q ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC" Name=vpc-endpoint-type,Values=Gateway --query "length(VpcEndpoints[?ends_with(ServiceName, '.s3')])")" != "0" ]; then
    noplant nat-no-s3-endpoint,nat-no-routes "the default VPC already has an S3 gateway endpoint"
    return 0
  fi
  if NE=$(try nat-no-s3-endpoint,nat-no-routes q ec2 allocate-address --domain vpc --tag-specifications "ResourceType=elastic-ip,Tags=[$TAGS]" --query AllocationId); then
    own_eip "$NE"
    if N=$(try nat-no-s3-endpoint,nat-no-routes q ec2 create-nat-gateway --subnet-id "$SUB1" --allocation-id "$NE" \
      --tag-specifications "ResourceType=natgateway,Tags=[$TAGS]" --query 'NatGateway.NatGatewayId'); then
      own_nat "$N"
      if try nat-no-s3-endpoint,nat-no-routes aws ec2 wait nat-gateway-available --nat-gateway-ids "$N"; then
        expect u1 nat-no-s3-endpoint "$VPC"
        # idle-nat took unrouted NAT gateways over from nat-no-routes: either one proves it.
        expect u0 nat-no-routes,idle-nat "$N"
      fi
    fi
  fi
  soft u1 cost-hub "" "account state: shows only while the account is not enrolled in Cost Optimization Hub"
}

# flowlog <VPC|Subnet> <resource ID> <log group> <role ARN>: prints the flow
# log's ID. AWS answers a bad request (a role IAM hasn't spread yet) with an
# Unsuccessful entry and no error: here that is an error, so retry tries again.
flowlog() {
  local out id code msg
  out=$(q ec2 create-flow-logs --resource-type "$1" --resource-ids "$2" --traffic-type ALL \
    --log-destination-type cloud-watch-logs --log-group-name "$3" --deliver-logs-permission-arn "$4" \
    --tag-specifications "ResourceType=vpc-flow-log,Tags=[$TAGS]" \
    --query '[FlowLogIds[0], Unsuccessful[0].Error.Code, Unsuccessful[0].Error.Message]') || return 1
  IFS=$'\t' read -r id code msg <<< "$out"
  if [ -n "$id" ] && [ "$id" != None ]; then
    printf '%s\n' "$id"
    return 0
  fi
  echo "create-flow-logs made no flow log for $2: $code: $msg" >&2
  return 1
}

# ---- network: its own VPC, so endpoint-extra-zones sees one busy zone
stage_network() {
  local NVPC NSA NSB NSC NSG FLR FLA NI EP N RT LG1 LG2 FL1 FL2 WAF HC ZONE ESUBS
  log "network: own VPC (no internet gateway) with three subnets"
  if ! NVPC=$(try "$(stage_list network)" q ec2 create-vpc --cidr-block 10.98.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[$TAGS,{Key=Name,Value=cs-$SID-net}]" --query Vpc.VpcId); then
    return 0
  fi
  own_vpc "$NVPC"
  aws ec2 wait vpc-available --vpc-ids "$NVPC"
  aws ec2 modify-vpc-attribute --vpc-id "$NVPC" --enable-dns-hostnames '{"Value":true}'
  NSA=$(mk q ec2 create-subnet --vpc-id "$NVPC" --cidr-block 10.98.1.0/24 --availability-zone "$ZA" --tag-specifications "ResourceType=subnet,Tags=[$TAGS]" --query Subnet.SubnetId)
  own_subnet "$NSA"
  NSB=$(mk q ec2 create-subnet --vpc-id "$NVPC" --cidr-block 10.98.2.0/24 --availability-zone "$ZB" --tag-specifications "ResourceType=subnet,Tags=[$TAGS]" --query Subnet.SubnetId)
  own_subnet "$NSB"
  ESUBS=("$NSA" "$NSB")
  if [ -n "$ZC" ]; then # two zones are enough: the endpoint is then extra in one
    NSC=$(mk q ec2 create-subnet --vpc-id "$NVPC" --cidr-block 10.98.3.0/24 --availability-zone "$ZC" --tag-specifications "ResourceType=subnet,Tags=[$TAGS]" --query Subnet.SubnetId)
    own_subnet "$NSC"
    ESUBS+=("$NSC")
  fi
  NSG=$(q ec2 describe-security-groups --filters Name=vpc-id,Values="$NVPC" Name=group-name,Values=default --query 'SecurityGroups[0].GroupId')

  # Created first so IAM has spread it before the flow logs use it.
  FLR=cs-$SID-flowlogs
  maybe 4 free "IAM role $FLR" del_role "$FLR" -- q iam get-role --role-name "$FLR" --query Role.RoleName
  if FLA=$(try flow-logs-duplicate make_role "$FLR" vpc-flow-logs.amazonaws.com); then
    own_role "$FLR"
    aws iam put-role-policy --role-name "$FLR" --policy-name write-logs --policy-document \
      '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["logs:CreateLogStream","logs:PutLogEvents","logs:DescribeLogGroups","logs:DescribeLogStreams"],"Resource":"*"}]}'
  else FLA=""; fi

  log "network: t3.micro in zone $ZA serving HTTP and calling STS through the endpoint"
  if NI=$(try quiet-classic-lb,endpoint-extra-zones q ec2 run-instances --image-id "$AMI" --instance-type t3.micro \
    --subnet-id "$NSA" --security-group-ids "$NSG" \
    --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeType=gp3,VolumeSize=8,DeleteOnTermination=true}' \
    --tag-specifications "ResourceType=instance,Tags=[$TAGS]" "ResourceType=volume,Tags=[$TAGS]" --query 'Instances[0].InstanceId' \
    --user-data "#!/bin/bash
cd /tmp && nohup python3 -m http.server 80 > /dev/null 2>&1 &
while true; do curl -s -o /dev/null https://sts.$R.amazonaws.com/; sleep 5; done"); then
    own_instance "$NI"
  else NI=""; fi

  log "network: interface endpoints (STS in every subnet, KMS and S3 in one)"
  if [ -n "$NI" ] && EP=$(try endpoint-extra-zones q ec2 create-vpc-endpoint --vpc-id "$NVPC" --vpc-endpoint-type Interface \
    --service-name "com.amazonaws.$R.sts" --subnet-ids "${ESUBS[@]}" --security-group-ids "$NSG" --private-dns-enabled \
    --tag-specifications "ResourceType=vpc-endpoint,Tags=[$TAGS]" --query VpcEndpoint.VpcEndpointId); then
    own_endpoint "$EP"
    soft u0 endpoint-extra-zones "$EP" "needs the endpoint's first BytesProcessed datapoint (the instance calls STS every 5 s)"
  fi
  if EP=$(try idle-endpoint q ec2 create-vpc-endpoint --vpc-id "$NVPC" --vpc-endpoint-type Interface \
    --service-name "com.amazonaws.$R.kms" --subnet-ids "$NSA" --security-group-ids "$NSG" --no-private-dns-enabled \
    --tag-specifications "ResourceType=vpc-endpoint,Tags=[$TAGS]" --query VpcEndpoint.VpcEndpointId); then
    own_endpoint "$EP"
    soft u0 idle-endpoint "$EP" "needs CloudWatch to answer for the endpoint's BytesProcessed (a new endpoint may have no series yet)"
  fi
  if EP=$(try paid-s3-endpoint q ec2 create-vpc-endpoint --vpc-id "$NVPC" --vpc-endpoint-type Interface \
    --service-name "com.amazonaws.$R.s3" --subnet-ids "$NSA" --security-group-ids "$NSG" --no-private-dns-enabled \
    --tag-specifications "ResourceType=vpc-endpoint,Tags=[$TAGS]" --query VpcEndpoint.VpcEndpointId); then
    own_endpoint "$EP"
    expect u1 paid-s3-endpoint "$EP"
  fi

  log "network: private NAT gateway that a route table points at"
  if N=$(try idle-nat q ec2 create-nat-gateway --subnet-id "$NSA" --connectivity-type private \
    --tag-specifications "ResourceType=natgateway,Tags=[$TAGS]" --query 'NatGateway.NatGatewayId'); then
    own_nat "$N"
    RT=$(mk q ec2 create-route-table --vpc-id "$NVPC" --tag-specifications "ResourceType=route-table,Tags=[$TAGS]" --query RouteTable.RouteTableId)
    track 3 free "route table $RT" retrydel 12 10 aws ec2 delete-route-table --route-table-id "$RT" -- \
      q ec2 describe-route-tables --route-table-ids "$RT" --query 'RouteTables[].RouteTableId'
    if try idle-nat aws ec2 wait nat-gateway-available --nat-gateway-ids "$N"; then
      aws ec2 create-route --route-table-id "$RT" --destination-cidr-block 0.0.0.0/0 --nat-gateway-id "$N" > /dev/null
      soft u0 idle-nat "$N" "needs the NAT gateway's first BytesOutToDestination datapoint"
    fi
  fi

  log "network: two internal Classic Load Balancers, one empty, one with a healthy instance"
  maybe 1 billable "Classic Load Balancer cs-$SID-e" aws elb delete-load-balancer --load-balancer-name "cs-$SID-e"
  [ -z "$NI" ] || maybe 1 billable "Classic Load Balancer cs-$SID-q" aws elb delete-load-balancer --load-balancer-name "cs-$SID-q"
  if try idle-classic-lb aws elb create-load-balancer --load-balancer-name "cs-$SID-e" --scheme internal \
    --listeners Protocol=HTTP,LoadBalancerPort=80,InstanceProtocol=HTTP,InstancePort=80 \
    --subnets "$NSA" --security-groups "$NSG" --tags "Key=costhound-smoke,Value=$RUN" > /dev/null; then
    track 1 billable "Classic Load Balancer cs-$SID-e" aws elb delete-load-balancer --load-balancer-name "cs-$SID-e" -- \
      q elb describe-load-balancers --load-balancer-names "cs-$SID-e" --query 'LoadBalancerDescriptions[].LoadBalancerName'
    expect u1 idle-classic-lb "cs-$SID-e"
  fi
  if [ -n "$NI" ] && try quiet-classic-lb aws elb create-load-balancer --load-balancer-name "cs-$SID-q" --scheme internal \
    --listeners Protocol=HTTP,LoadBalancerPort=80,InstanceProtocol=HTTP,InstancePort=80 \
    --subnets "$NSA" --security-groups "$NSG" --tags "Key=costhound-smoke,Value=$RUN" > /dev/null; then
    track 1 billable "Classic Load Balancer cs-$SID-q" aws elb delete-load-balancer --load-balancer-name "cs-$SID-q" -- \
      q elb describe-load-balancers --load-balancer-names "cs-$SID-q" --query 'LoadBalancerDescriptions[].LoadBalancerName'
    aws elb configure-health-check --load-balancer-name "cs-$SID-q" \
      --health-check Target=HTTP:80/,Interval=10,Timeout=5,UnhealthyThreshold=2,HealthyThreshold=2 > /dev/null
    aws ec2 wait instance-running --instance-ids "$NI"
    aws elb register-instances-with-load-balancer --load-balancer-name "cs-$SID-q" --instances "$NI" > /dev/null
    if try quiet-classic-lb waitfor 10 InService q elb describe-instance-health --load-balancer-name "cs-$SID-q" --query 'InstanceStates[0].State'; then
      soft u0 quiet-classic-lb "cs-$SID-q" "needs the load balancer's first HealthyHostCount datapoint"
    fi
  fi

  if [ -n "$FLA" ]; then
    log "network: a VPC flow log and a flow log on one of its subnets"
    LG1=/costhound-smoke/$RUN/flow-vpc LG2=/costhound-smoke/$RUN/flow-subnet
    mk aws logs create-log-group --log-group-name "$LG1" --tags "costhound-smoke=$RUN"
    own_loggroup "$LG1"
    mk aws logs create-log-group --log-group-name "$LG2" --tags "costhound-smoke=$RUN"
    own_loggroup "$LG2"
    # Retried while IAM spreads the role; a lost answer is found by its target.
    if FL1=$(try flow-logs-duplicate retry 6 10 q ec2 describe-flow-logs --filter "Name=resource-id,Values=$NVPC" --query 'FlowLogs[0].FlowLogId' -- \
      flowlog VPC "$NVPC" "$LG1" "$FLA"); then
      track 1 billable "flow log $FL1" aws ec2 delete-flow-logs --flow-log-ids "$FL1" -- \
        q ec2 describe-flow-logs --flow-log-ids "$FL1" --query 'FlowLogs[].FlowLogId'
      if FL2=$(try flow-logs-duplicate retry 6 10 q ec2 describe-flow-logs --filter "Name=resource-id,Values=$NSA" --query 'FlowLogs[0].FlowLogId' -- \
        flowlog Subnet "$NSA" "$LG2" "$FLA"); then
        track 1 billable "flow log $FL2" aws ec2 delete-flow-logs --flow-log-ids "$FL2" -- \
          q ec2 describe-flow-logs --flow-log-ids "$FL2" --query 'FlowLogs[].FlowLogId'
        expect u1 flow-logs-duplicate "$FL2"
      fi
    fi
  fi

  log "network: regional WAF web ACL attached to nothing"
  maybe 1 billable "WAF web ACL cs-$SID" note "wafv2 delete-web-acl --scope REGIONAL --name cs-$SID --id <its Id> --lock-token <its LockToken> (wafv2 list-web-acls --scope REGIONAL shows both)"
  if WAF=$(try waf-unused-web-acl q wafv2 create-web-acl --name "cs-$SID" --scope REGIONAL --default-action 'Allow={}' \
    --visibility-config "SampledRequestsEnabled=false,CloudWatchMetricsEnabled=false,MetricName=cs$SID" \
    --tags "Key=costhound-smoke,Value=$RUN" --query Summary.Id); then
    track 1 billable "WAF web ACL cs-$SID" del_waf "cs-$SID" "$WAF" -- q wafv2 get-web-acl --scope REGIONAL --name "cs-$SID" --id "$WAF" --query WebACL.Id
    expect u1 waf-unused-web-acl "cs-$SID"
  fi

  log "network: Route 53 health check nothing uses, and a hosted zone with only NS and SOA"
  # A calculated check bills as an AWS-endpoint check: the first 50 are free.
  # Both are tagged only after their create, so the proof also asks by name.
  maybe 1 billable "Route 53 health check with caller reference cs-$SID-hc" \
    note "route53 delete-health-check --health-check-id <the Id that route53 list-health-checks shows for caller reference cs-$SID-hc>" -- \
    q route53 list-health-checks --query "HealthChecks[?CallerReference=='cs-$SID-hc'].Id"
  if HC=$(try r53-unused-health-check q route53 create-health-check --caller-reference "cs-$SID-hc" \
    --health-check-config '{"Type":"CALCULATED","HealthThreshold":0,"ChildHealthChecks":[]}' --query HealthCheck.Id); then
    track 1 billable "Route 53 health check $HC" aws route53 delete-health-check --health-check-id "$HC" -- \
      q route53 get-health-check --health-check-id "$HC" --query HealthCheck.Id
    aws route53 change-tags-for-resource --resource-type healthcheck --resource-id "$HC" --add-tags "Key=costhound-smoke,Value=$RUN"
    expect u1 r53-unused-health-check "$HC"
  fi
  # Free when it is deleted within 12 hours. Nobody owns this name, so nothing queries it.
  maybe 1 billable "Route 53 hosted zone costhound-smoke-$SID.com" \
    note "route53 delete-hosted-zone --id <the Id that route53 list-hosted-zones-by-name --dns-name costhound-smoke-$SID.com shows>" -- \
    q route53 list-hosted-zones-by-name --dns-name "costhound-smoke-$SID.com" --max-items 1 --query "HostedZones[?Name=='costhound-smoke-$SID.com.'].Id"
  if ZONE=$(try empty-hosted-zone q route53 create-hosted-zone --name "costhound-smoke-$SID.com" --caller-reference "cs-$SID-zone" \
    --hosted-zone-config Comment=costhound-smoke --query HostedZone.Id); then
    ZONE=${ZONE#/hostedzone/}
    track 1 billable "Route 53 hosted zone $ZONE" aws route53 delete-hosted-zone --id "$ZONE" -- \
      q route53 get-hosted-zone --id "$ZONE" --query HostedZone.Id
    aws route53 change-tags-for-resource --resource-type hostedzone --resource-id "$ZONE" --add-tags "Key=costhound-smoke,Value=$RUN"
    expect u1 empty-hosted-zone "$ZONE"
  fi
}

# ---- compute
stage_compute() {
  local I1 AZ RV GV IO LT LR LRA ZIP F1 F2 TD VA SA IMG
  if [ -z "$VPC" ]; then
    noplant "$(stage_list compute)" "no default VPC in $R"
    return 0
  fi
  log "compute: running t3.micro, gp2 root, gp3 and io1 data disks, detailed monitoring, public IPv4"
  if I1=$(try ec2-graviton,gp2-to-gp3,public-ipv4-in-use,idle-ec2,ec2-detailed-monitoring,piops-to-gp3,idle-attached-ebs q ec2 run-instances --image-id "$AMI" --instance-type t3.micro --subnet-id "$SUB1" \
    --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeType=gp2,VolumeSize=8,DeleteOnTermination=true}' \
    'DeviceName=/dev/sdg,Ebs={VolumeType=gp3,VolumeSize=1,DeleteOnTermination=true}' \
    --tag-specifications "ResourceType=instance,Tags=[$TAGS]" "ResourceType=volume,Tags=[$TAGS]" --query 'Instances[0].InstanceId'); then
    own_instance "$I1"
    aws ec2 wait instance-running --instance-ids "$I1"
    AZ=$(q ec2 describe-instances --instance-ids "$I1" --query 'Reservations[0].Instances[0].Placement.AvailabilityZone')
    RV=$(q ec2 describe-volumes --filters Name=attachment.instance-id,Values="$I1" Name=attachment.device,Values=/dev/xvda --query 'Volumes[0].VolumeId')
    GV=$(q ec2 describe-volumes --filters Name=attachment.instance-id,Values="$I1" Name=attachment.device,Values=/dev/sdg --query 'Volumes[0].VolumeId')
    expect u1 ec2-graviton "$I1"
    expect u1 gp2-to-gp3 "$RV"
    expect u1 public-ipv4-in-use "$I1"
    soft u0 idle-ec2 "$I1" "booting can push CPU past the 10% peak idle-ec2 allows for the day"
    soft u0 idle-attached-ebs "$GV" "needs the volume's first CloudWatch datapoints"
    if try ec2-detailed-monitoring aws ec2 monitor-instances --instance-ids "$I1" > /dev/null; then
      expect u1 ec2-detailed-monitoring "$I1"
    fi
    if IO=$(try piops-to-gp3 q ec2 create-volume --availability-zone "$AZ" --size 4 --volume-type io1 --iops 100 \
      --tag-specifications "ResourceType=volume,Tags=[$TAGS]" --query VolumeId); then
      own_volume "$IO"
      aws ec2 wait volume-available --volume-ids "$IO"
      aws ec2 attach-volume --volume-id "$IO" --instance-id "$I1" --device /dev/sdf > /dev/null
      aws ec2 wait volume-in-use --volume-ids "$IO"
      expect u1 piops-to-gp3 "$IO"
      soft u0 idle-attached-ebs "$IO" "needs the volume's first CloudWatch datapoints"
    fi
  fi

  log "compute: Auto Scaling group of one on-demand t3.micro tagged env=dev"
  maybe 2 free "launch template cs-$SID" aws ec2 delete-launch-template --launch-template-name "cs-$SID"
  maybe 1 billable "Auto Scaling group cs-$SID" aws autoscaling delete-auto-scaling-group --auto-scaling-group-name "cs-$SID" --force-delete
  if LT=$(try spot-candidate-nonprod q ec2 create-launch-template --launch-template-name "cs-$SID" \
    --tag-specifications "ResourceType=launch-template,Tags=[$TAGS]" --query LaunchTemplate.LaunchTemplateId \
    --launch-template-data "{\"ImageId\":\"$AMI\",\"InstanceType\":\"t3.micro\",\"TagSpecifications\":[{\"ResourceType\":\"volume\",\"Tags\":[{\"Key\":\"costhound-smoke\",\"Value\":\"$RUN\"}]}]}"); then
    track 2 free "launch template $LT" aws ec2 delete-launch-template --launch-template-id "$LT" -- \
      q ec2 describe-launch-templates --launch-template-ids "$LT" --query 'LaunchTemplates[].LaunchTemplateId'
    if try spot-candidate-nonprod aws autoscaling create-auto-scaling-group --auto-scaling-group-name "cs-$SID" \
      --launch-template "LaunchTemplateId=$LT,Version=\$Latest" --min-size 1 --max-size 1 --desired-capacity 1 \
      --vpc-zone-identifier "$SUB1" --tags "Key=env,Value=dev,PropagateAtLaunch=true" "Key=costhound-smoke,Value=$RUN,PropagateAtLaunch=true"; then
      track 1 billable "Auto Scaling group cs-$SID" aws autoscaling delete-auto-scaling-group --auto-scaling-group-name "cs-$SID" --force-delete -- \
        q autoscaling describe-auto-scaling-groups --auto-scaling-group-names "cs-$SID" --query 'AutoScalingGroups[].AutoScalingGroupName'
      undo 1w waitgone 15 q autoscaling describe-auto-scaling-groups --auto-scaling-group-names "cs-$SID" --query 'AutoScalingGroups[].AutoScalingGroupName'
      if try spot-candidate-nonprod waitfor 10 1 q autoscaling describe-auto-scaling-groups --auto-scaling-group-names "cs-$SID" \
        --query "length(AutoScalingGroups[0].Instances[?LifecycleState=='InService'])"; then
        expect u1 spot-candidate-nonprod "cs-$SID"
      fi
    fi
  fi

  log "compute: two x86 Lambda functions, one timing out and one failing, called asynchronously"
  LR=cs-$SID-lambda
  maybe 4 free "IAM role $LR" del_role "$LR" -- q iam get-role --role-name "$LR" --query Role.RoleName
  # No policy at all: the functions can't create log groups, so nothing is left in CloudWatch Logs.
  if LRA=$(try lambda-x86,lambda-errors,lambda-timeouts make_role "$LR" lambda.amazonaws.com); then
    own_role "$LR"
    ZIP=.e2e/smoke-lambda.zip
    python3 - "$ZIP" << 'PY'
import sys, zipfile
src = ("import time\n\n"
       "def slow(event, context):\n    time.sleep(3)\n\n"
       "def fail(event, context):\n    time.sleep(180)\n    raise RuntimeError('costhound smoke test: planned failure')\n")
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("smoke.py", src)
PY
    F1=cs-$SID-timeout F2=cs-$SID-errors
    LAMBDA_CONC=$(q lambda get-account-settings --query AccountLimit.ConcurrentExecutions 2> /dev/null) || LAMBDA_CONC=""
    case "$LAMBDA_CONC" in '' | *[!0-9]*) LAMBDA_CONC=1000 ;; esac # unknown: try, and let the 40-minute cap judge
    maybe 1 free "Lambda function $F1" aws lambda delete-function --function-name "$F1"
    if try lambda-x86,lambda-timeouts retry 6 10 q lambda get-function --function-name "$F1" --query Configuration.FunctionName -- \
      aws lambda create-function --function-name "$F1" --runtime python3.12 --architectures x86_64 \
      --role "$LRA" --handler smoke.slow --timeout 1 --memory-size 128 --zip-file "fileb://$ZIP" --tags "costhound-smoke=$RUN" > /dev/null; then
      track 1 free "Lambda function $F1" aws lambda delete-function --function-name "$F1" -- \
        q lambda get-function --function-name "$F1" --query Configuration.FunctionName
      aws lambda wait function-active-v2 --function-name "$F1"
      aws lambda put-function-event-invoke-config --function-name "$F1" --maximum-retry-attempts 0 > /dev/null
      expect u1 lambda-x86 "$F1"
      # The account runs only a few calls at once (5 on a new one), and both
      # functions share them: the 110 short calls finish before the long ones start.
      LAMBDA_T=$(date +%s)
      if try lambda-timeouts invoke "$F1" 110 &&
        try lambda-timeouts lambda_until "$F1" Invocations 100 $((LAMBDA_T - 120)) 15; then
        expect u1 lambda-timeouts "$F1"
      fi
    fi
    # lambda-errors needs $5 a month from the failed calls: at 512 MB (the Free
    # plan's cap) that is about 19,700 s of them in a day. 112 errors x 180 s is
    # 20,160 s, about $5.10 a month projected; the 130 calls cost about $0.20
    # once, in the free tier. The account runs LAMBDA_CONC calls at once: at 20
    # they take about 17 minutes, at 1,000 about 3. Five at a time (a new
    # account) would take about 68 minutes, more than the run waits, so the
    # function isn't made at all there.
    if [ "$LAMBDA_CONC" -lt 20 ]; then
      noplant lambda-errors "account Lambda concurrency $LAMBDA_CONC: the \$5 floor needs about 20,000 s of failing calls at 512 MB, about $(((112 * 180 + LAMBDA_CONC * 60 - 1) / (LAMBDA_CONC * 60))) min at $LAMBDA_CONC at once (the run waits at most 40)"
    else
      maybe 1 free "Lambda function $F2" aws lambda delete-function --function-name "$F2"
      if try lambda-errors retry 6 10 q lambda get-function --function-name "$F2" --query Configuration.FunctionName -- \
        aws lambda create-function --function-name "$F2" --runtime python3.12 --architectures x86_64 \
        --role "$LRA" --handler smoke.fail --timeout 300 --memory-size 512 --zip-file "fileb://$ZIP" --tags "costhound-smoke=$RUN" > /dev/null; then
        track 1 free "Lambda function $F2" aws lambda delete-function --function-name "$F2" -- \
          q lambda get-function --function-name "$F2" --query Configuration.FunctionName
        aws lambda wait function-active-v2 --function-name "$F2"
        aws lambda put-function-event-invoke-config --function-name "$F2" --maximum-retry-attempts 0 > /dev/null
        LAMBDA_T=$(date +%s)
        if try lambda-errors invoke "$F2" 130; then LAMBDA_F2=$F2; fi
      fi
    fi
  fi

  log "compute: Fargate service, one x86 task (256 CPU, 512 MB) that sleeps"
  maybe 2 free "ECS cluster cs-$SID" aws ecs delete-cluster --cluster "cs-$SID"
  maybe 2 free "ECS task definitions of family cs-$SID" note "ecs list-task-definitions --family-prefix cs-$SID, then ecs deregister-task-definition and ecs delete-task-definitions for each"
  maybe 1 billable "ECS service cs-$SID" aws ecs delete-service --cluster "cs-$SID" --service "cs-$SID" --force
  if try fargate-x86 ecs_role && try fargate-x86 aws ecs create-cluster --cluster-name "cs-$SID" --tags "key=costhound-smoke,value=$RUN" > /dev/null; then
    track 2 free "ECS cluster cs-$SID" retrydel 12 10 aws ecs delete-cluster --cluster "cs-$SID" -- \
      q ecs describe-clusters --clusters "cs-$SID" --query "clusters[?status!='INACTIVE'].clusterName"
    TD=$(mk q ecs register-task-definition --family "cs-$SID" --network-mode awsvpc --requires-compatibilities FARGATE --cpu 256 --memory 512 \
      --container-definitions '[{"name":"sleep","image":"public.ecr.aws/docker/library/busybox:latest","command":["sleep","3600"],"essential":true}]' \
      --tags "key=costhound-smoke,value=$RUN" --query taskDefinition.taskDefinitionArn)
    track 2 free "ECS task definition $TD" del_taskdef "$TD" -- \
      q ecs list-task-definitions --family-prefix "cs-$SID" --status ACTIVE --query 'taskDefinitionArns[]'
    # A service-linked role made a moment ago can't be assumed yet: wait for it.
    if try fargate-x86 retry_on "Unable to assume the service linked role" 12 10 \
      aws ecs create-service --cluster "cs-$SID" --service-name "cs-$SID" --task-definition "$TD" --desired-count 1 \
      --launch-type FARGATE --network-configuration "awsvpcConfiguration={subnets=[$SUB1],securityGroups=[$DSG],assignPublicIp=ENABLED}" \
      --tags "key=costhound-smoke,value=$RUN" > /dev/null; then
      track 1 billable "ECS service cs-$SID" aws ecs delete-service --cluster "cs-$SID" --service "cs-$SID" --force -- \
        q ecs describe-services --cluster "cs-$SID" --services "cs-$SID" --query "services[?status!='INACTIVE'].serviceName"
      undo 1w aws ecs wait services-inactive --cluster "cs-$SID" --services "cs-$SID"
      if try fargate-x86 aws ecs wait services-stable --cluster "cs-$SID" --services "cs-$SID"; then
        expect u1 fargate-x86 "cs-$SID"
      fi
    fi
  fi

  log "compute: AMI from a blank 1 GiB snapshot, never launched"
  if VA=$(try unused-ami q ec2 create-volume --availability-zone "$AZ1" --size 1 --volume-type gp3 \
    --tag-specifications "ResourceType=volume,Tags=[$TAGS]" --query VolumeId); then
    own_volume "$VA"
    aws ec2 wait volume-available --volume-ids "$VA"
    SA=$(mk q ec2 create-snapshot --volume-id "$VA" --tag-specifications "ResourceType=snapshot,Tags=[$TAGS]" --query SnapshotId)
    own_snapshot "$SA"
    aws ec2 wait snapshot-completed --snapshot-ids "$SA"
    aws ec2 delete-volume --volume-id "$VA"
    maybe 1 billable "AMI cs-$SID" note "ec2 deregister-image --image-id <the ImageId that ec2 describe-images --owners self --filters Name=name,Values=cs-$SID shows>"
    if IMG=$(try unused-ami q ec2 register-image --name "cs-$SID" --root-device-name /dev/xvda \
      --block-device-mappings "DeviceName=/dev/xvda,Ebs={SnapshotId=$SA,DeleteOnTermination=true}" \
      --architecture x86_64 --virtualization-type hvm --ena-support --tag-specifications "ResourceType=image,Tags=[$TAGS]" --query ImageId); then
      track 1 billable "AMI $IMG" aws ec2 deregister-image --image-id "$IMG" -- q ec2 describe-images --image-ids "$IMG" --query 'Images[].ImageId'
      expect u1 unused-ami "$IMG"
    fi
  fi
}
invoke() { # invoke <function> <times>: asynchronous calls, eight at a time
  seq "$2" | xargs -P 8 -I{} aws --profile "$PROFILE" --region "$R" lambda invoke --function-name "$1" --invocation-type Event /dev/null > /dev/null
}
# lambda_until <function> <metric> <at least> <since, epoch s> <minutes>: polls
# the function's CloudWatch sum (every SMOKE_POLL seconds, 30 by default)
# until it reaches the number. It leaves the last sum in LAMBDA_N, and in
# LAMBDA_ERR what CloudWatch said when the last ask failed.
LAMBDA_N=0 LAMBDA_ERR=""
lambda_until() {
  local n=0 end=$((SECONDS + $5 * 60)) err
  err=$(mktemp)
  while :; do
    chk
    LAMBDA_ERR=""
    n=$(q cloudwatch get-metric-statistics --namespace AWS/Lambda --metric-name "$2" --dimensions "Name=FunctionName,Value=$1" \
      --start-time "$4" --end-time "$(($(date +%s) + 60))" --period 60 --statistics Sum --query 'sum(Datapoints[].Sum)' 2> "$err") ||
      { LAMBDA_ERR=$(tr '\n' ' ' < "$err" | cut -c1-300); n=0; }
    n=${n%%.*}
    case "$n" in '' | *[!0-9]*) n=0 ;; esac
    LAMBDA_N=$n
    if [ "$n" -ge "$3" ]; then
      rm -f "$err"
      say "$1: $n $2 so far"
      return 0
    fi
    [ "$SECONDS" -lt "$end" ] || break
    sleep "${SMOKE_POLL:-30}"
  done
  rm -f "$err"
  if [ -n "$LAMBDA_ERR" ]; then
    echo "$1: CloudWatch didn't answer: $LAMBDA_ERR" >&2
  else
    echo "$1: only $n $2 after $5 minutes (needs $3); the account runs only a few Lambda calls at once" >&2
  fi
  return 1
}
LAMBDA_F2="" LAMBDA_T=0 LAMBDA_CONC=1000
finish_compute() {
  local left
  [ -n "$LAMBDA_F2" ] || return 0
  left=$((40 - ($(date +%s) - LAMBDA_T) / 60))
  [ "$left" -gt 1 ] || left=1
  log "compute: waiting until $LAMBDA_F2 has failed 112 times ($LAMBDA_CONC calls at a time; at most $left more minutes)"
  if lambda_until "$LAMBDA_F2" Errors 112 $((LAMBDA_T - 120)) "$left" 2> /dev/null; then
    expect u1 lambda-errors "$LAMBDA_F2"
  elif [ -n "$LAMBDA_ERR" ]; then
    # CloudWatch itself refused or failed: that is not the account's pace.
    echo "error|lambda-errors|CloudWatch: $LAMBDA_ERR" >> "$SKIPS"
    say "SKIPPED (ERROR, fails the run): lambda-errors: CloudWatch: $LAMBDA_ERR"
  else
    # The account's few concurrent calls, and AWS backing off throttled
    # asynchronous calls for up to 5 minutes, set the pace: a shortfall at the
    # cap is the account's limit, not a costhound failure.
    noplant lambda-errors "account Lambda concurrency $LAMBDA_CONC: only $LAMBDA_N of 112 errors in 40 min"
  fi
}

# ---- data: the slow parts start first and are waited for in finish_data
CACHE="" API=""
start_data() {
  local i md=()
  log "data (started early): Redis 6.2 node, API Gateway stage with a 0.5 GB cache, 120 custom metrics"
  maybe 1 billable "ElastiCache cluster cs-$SID" aws elasticache delete-cache-cluster --cache-cluster-id "cs-$SID"
  maybe 1 billable "API Gateway REST API cs-$SID" note "apigateway delete-rest-api --rest-api-id <the id that apigateway get-rest-apis shows for cs-$SID>"
  if [ -z "$VPC" ]; then
    noplant elasticache-extended-support,elasticache-redis-to-valkey,idle-elasticache "no default VPC in $R"
  elif try elasticache-extended-support,elasticache-redis-to-valkey,idle-elasticache aws elasticache create-cache-cluster \
    --cache-cluster-id "cs-$SID" --engine redis --engine-version 6.2 --cache-node-type cache.t4g.micro --num-cache-nodes 1 \
    --tags "Key=costhound-smoke,Value=$RUN" > /dev/null; then
    CACHE=cs-$SID
    # A cluster still being created can't be deleted yet: the retries wait for it.
    track 1 billable "ElastiCache cluster $CACHE" retrydel 40 30 aws elasticache delete-cache-cluster --cache-cluster-id "$CACHE" -- \
      q elasticache describe-cache-clusters --cache-cluster-id "$CACHE" --query 'CacheClusters[].CacheClusterId'
    undo 1w waitgone 20 q elasticache describe-cache-clusters --cache-cluster-id "$CACHE" --query 'CacheClusters[].CacheClusterId'
  fi

  if API=$(try api-cache-unused q apigateway create-rest-api --name "cs-$SID" --endpoint-configuration types=REGIONAL \
    --tags "costhound-smoke=$RUN" --query id); then
    # API Gateway allows one delete-rest-api every 30 seconds per account.
    track 1 billable "API Gateway REST API $API (with a stage cache)" retrydel 6 30 aws apigateway delete-rest-api --rest-api-id "$API" -- \
      q apigateway get-rest-api --rest-api-id "$API" --query id
    local root
    root=$(q apigateway get-resources --rest-api-id "$API" --query "items[?path=='/'].id")
    aws apigateway put-method --rest-api-id "$API" --resource-id "$root" --http-method GET --authorization-type NONE > /dev/null
    aws apigateway put-integration --rest-api-id "$API" --resource-id "$root" --http-method GET --type MOCK \
      --request-templates '{"application/json":"{\"statusCode\": 200}"}' > /dev/null
    if ! try api-cache-unused aws apigateway create-deployment --rest-api-id "$API" --stage-name smoke \
      --cache-cluster-enabled --cache-cluster-size 0.5 > /dev/null; then API=""; fi
  else API=""; fi

  # ListMetrics can take up to 15 minutes to show a new metric: put them early.
  for i in $(seq 0 119); do md+=("MetricName=m$i,Value=1"); done
  if try custom-metrics aws cloudwatch put-metric-data --namespace "CostHoundSmoke/$SID" --metric-data "${md[@]:0:60}" &&
    try custom-metrics aws cloudwatch put-metric-data --namespace "CostHoundSmoke/$SID" --metric-data "${md[@]:60:60}"; then
    expect u1 custom-metrics "CostHoundSmoke/$SID"
    freenote "120 custom metrics in CostHoundSmoke/$SID: CloudWatch has no delete; they bill only for the hour they were put and expire after 15 months"
  fi
}

stage_data() {
  local B TB RAND BR BRA VB E1 E2 MT K LGI
  log "data: secret nobody reads, empty ECR repository"
  maybe 1 billable "secret cs-$SID" aws secretsmanager delete-secret --secret-id "cs-$SID" --force-delete-without-recovery
  maybe 1 free "ECR repository cs-$SID" aws ecr delete-repository --repository-name "cs-$SID" --force
  if try unused-secret aws secretsmanager create-secret --name "cs-$SID" --secret-string costhound-smoke --tags "Key=costhound-smoke,Value=$RUN" > /dev/null; then
    track 1 billable "secret cs-$SID" aws secretsmanager delete-secret --secret-id "cs-$SID" --force-delete-without-recovery -- \
      q secretsmanager describe-secret --secret-id "cs-$SID" --query '[@][?DeletedDate==null].Name'
    expect u1 unused-secret "cs-$SID"
  fi
  if try ecr-cleanup aws ecr create-repository --repository-name "cs-$SID" --tags "Key=costhound-smoke,Value=$RUN" > /dev/null; then
    track 1 free "ECR repository cs-$SID" aws ecr delete-repository --repository-name "cs-$SID" --force -- \
      q ecr describe-repositories --repository-names "cs-$SID" --query 'repositories[].repositoryName'
    expect u1 ecr-cleanup "cs-$SID"
  fi

  log "data: versioned bucket with no lifecycle rules"
  RAND=$(rand 3)
  B=costhound-smoke-$SID-$RAND
  # Tagged only after its create: the proof also asks by name.
  maybe 2 billable "S3 bucket $B" del_bucket "$B" -- q s3api list-buckets --query "Buckets[?Name=='$B'].Name"
  if try s3-abort-mpu,s3-versions-no-expiry mkbucket "$B"; then
    track 2 billable "S3 bucket $B" retrydel 3 20 del_bucket "$B" -- q s3api list-buckets --query "Buckets[?Name=='$B'].Name"
    aws s3api put-bucket-tagging --bucket "$B" --tagging "TagSet=[{Key=costhound-smoke,Value=$RUN}]"
    aws s3api put-bucket-versioning --bucket "$B" --versioning-configuration Status=Enabled
    expect u1 s3-abort-mpu "$B"
    expect u1 s3-versions-no-expiry "$B"
  fi

  log "data: three provisioned DynamoDB tables: idle; used at 11 write units; used, Standard-IA, at 45 write units"
  # ddb_table <name> <checks> <read units> <write units> <class> <use: 0|1>
  ddb_table() {
    maybe 1 billable "DynamoDB table $1" aws dynamodb delete-table --table-name "$1"
    try "$2" aws dynamodb create-table --table-name "$1" --attribute-definitions AttributeName=k,AttributeType=S \
      --key-schema AttributeName=k,KeyType=HASH --provisioned-throughput "ReadCapacityUnits=$3,WriteCapacityUnits=$4" \
      --table-class "$5" --tags "Key=costhound-smoke,Value=$RUN" > /dev/null || return 1
    track 1 billable "DynamoDB table $1" retrydel 20 15 aws dynamodb delete-table --table-name "$1" -- \
      q dynamodb describe-table --table-name "$1" --query Table.TableName
    undo 1w aws dynamodb wait table-not-exists --table-name "$1"
    [ "$6" = 1 ] || return 0
    aws dynamodb wait table-exists --table-name "$1"
    # Reads and writes, so idle-dynamodb's test never takes it.
    for i in 1 2 3 4 5 6 7 8 9 10; do
      aws dynamodb put-item --table-name "$1" --item "{\"k\":{\"S\":\"$i\"}}"
      aws dynamodb get-item --table-name "$1" --key "{\"k\":{\"S\":\"$i\"}}" > /dev/null
    done
  }
  if ddb_table "cs-$SID-idle" idle-dynamodb 1 1 STANDARD 0; then
    soft u0 idle-dynamodb "cs-$SID-idle" "needs the table's first ConsumedCapacity datapoints"
  fi
  # 11 write units: the no-autoscaling floor is $5 a month.
  if ddb_table "cs-$SID-busy" dynamodb-no-autoscaling 1 11 STANDARD 1; then
    expect u1 dynamodb-no-autoscaling "cs-$SID-busy"
  fi
  # Standard-IA capacity costs 25% more: at 45 write units moving to Standard
  # saves about $5.80 a month (20%), over the check's $5 and 15% floors.
  if ddb_table "cs-$SID-ia" dynamodb-table-class 1 45 STANDARD_INFREQUENT_ACCESS 1; then
    soft u0 dynamodb-table-class "cs-$SID-ia" "needs the table's first ConsumedCapacity datapoints, and AWS not counting the table's creation as a class change (the check waits 30 days after one)"
  fi

  log "data: AWS Backup recovery point of a 1 GiB volume that is then deleted"
  BR=cs-$SID-backup
  maybe 4 free "IAM role $BR" del_role "$BR" -- q iam get-role --role-name "$BR" --query Role.RoleName
  maybe 2 billable "AWS Backup vault cs-$SID" del_vault "cs-$SID"
  if BRA=$(try backup-orphans make_role "$BR" backup.amazonaws.com); then
    own_role "$BR"
    aws iam attach-role-policy --role-name "$BR" --policy-arn arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForBackup
    # The proof lists vaults: DescribeBackupVault on a deleted vault answers
    # AccessDeniedException "Insufficient privileges", not a not-found error.
    if try backup-orphans aws backup create-backup-vault --backup-vault-name "cs-$SID" --backup-vault-tags "costhound-smoke=$RUN" > /dev/null; then
      track 2 billable "AWS Backup vault cs-$SID and its recovery points" del_vault "cs-$SID" -- \
        q backup list-backup-vaults --query "BackupVaultList[?BackupVaultName=='cs-$SID'].BackupVaultName"
      VB=$(mk q ec2 create-volume --availability-zone "$AZ1" --size 1 --volume-type gp3 --tag-specifications "ResourceType=volume,Tags=[$TAGS]" --query VolumeId)
      own_volume "$VB"
      aws ec2 wait volume-available --volume-ids "$VB"
      if backup_volume "$VB" "$BRA"; then
        aws ec2 delete-volume --volume-id "$VB"
        aws ec2 wait volume-deleted --volume-ids "$VB"
        expect u1 backup-orphans "$VB"
      fi
    fi
  fi

  log "data: two EFS file systems at 1 MiB/s provisioned, one with no mount target, one with a mount target and no client"
  maybe 2 billable "EFS file system with creation token cs-$SID-a" note "efs delete-file-system --file-system-id <the FileSystemId that efs describe-file-systems --creation-token cs-$SID-a shows>"
  if E1=$(try efs-no-mount-targets q efs create-file-system --creation-token "cs-$SID-a" --throughput-mode provisioned \
    --provisioned-throughput-in-mibps 1 --tags "Key=costhound-smoke,Value=$RUN" "Key=Name,Value=cs-$SID-a" --query FileSystemId); then
    track 2 billable "EFS file system $E1" retrydel 20 15 aws efs delete-file-system --file-system-id "$E1" -- \
      q efs describe-file-systems --file-system-id "$E1" --query 'FileSystems[].FileSystemId'
    undo 2w waitgone 5 q efs describe-file-systems --file-system-id "$E1" --query 'FileSystems[].FileSystemId'
    expect u1 efs-no-mount-targets "$E1"
  fi
  [ -n "$VPC" ] || noplant idle-efs "no default VPC in $R"
  [ -z "$VPC" ] || maybe 2 billable "EFS file system with creation token cs-$SID-b" note "efs delete-mount-target for its mount target, then efs delete-file-system --file-system-id <the FileSystemId that efs describe-file-systems --creation-token cs-$SID-b shows>"
  if [ -n "$VPC" ] && E2=$(try idle-efs q efs create-file-system --creation-token "cs-$SID-b" --throughput-mode provisioned \
    --provisioned-throughput-in-mibps 1 --tags "Key=costhound-smoke,Value=$RUN" "Key=Name,Value=cs-$SID-b" --query FileSystemId); then
    track 2 billable "EFS file system $E2" retrydel 20 15 aws efs delete-file-system --file-system-id "$E2" -- \
      q efs describe-file-systems --file-system-id "$E2" --query 'FileSystems[].FileSystemId'
    undo 2w waitgone 5 q efs describe-file-systems --file-system-id "$E2" --query 'FileSystems[].FileSystemId'
    if try idle-efs waitfor 5 available q efs describe-file-systems --file-system-id "$E2" --query 'FileSystems[0].LifeCycleState' &&
      MT=$(try idle-efs q efs create-mount-target --file-system-id "$E2" --subnet-id "$SUB1" --security-groups "$DSG" --query MountTargetId); then
      track 1 billable "EFS mount target $MT" aws efs delete-mount-target --mount-target-id "$MT" -- \
        q efs describe-mount-targets --mount-target-id "$MT" --query 'MountTargets[].MountTargetId'
      undo 1w waitgone 10 q efs describe-mount-targets --mount-target-id "$MT" --query 'MountTargets[].MountTargetId'
      soft u0 idle-efs "$E2" "needs a complete ClientConnections series for the new file system"
    fi
  fi

  log "data: disabled KMS key"
  if K=$(try disabled-kms-key q kms create-key --description "costhound smoke $RUN" --tags "TagKey=costhound-smoke,TagValue=$RUN" --query KeyMetadata.KeyId); then
    # A key can't be deleted at once: it waits at least 7 days, and AWS doesn't bill a key pending deletion.
    track 1 billable "KMS key $K (not yet scheduled for deletion)" aws kms schedule-key-deletion --key-id "$K" --pending-window-in-days 7 -- \
      q kms describe-key --key-id "$K" --query "[KeyMetadata][?KeyState!='PendingDeletion'].KeyId"
    freenote "KMS key $K is pending deletion for 7 days; AWS doesn't bill keys scheduled for deletion"
    aws kms disable-key --key-id "$K"
    expect u1 disabled-kms-key "$K"
  fi

  log "data: two single-Region trails logging the same management events"
  TB=costhound-smoke-$SID-$RAND-trail
  maybe 2 billable "S3 bucket $TB (trail logs)" del_bucket "$TB" -- q s3api list-buckets --query "Buckets[?Name=='$TB'].Name"
  maybe 1 billable "CloudTrail trail cs-$SID-a" aws cloudtrail delete-trail --name "cs-$SID-a"
  maybe 1 billable "CloudTrail trail cs-$SID-b" aws cloudtrail delete-trail --name "cs-$SID-b"
  if try cloudtrail-duplicate mkbucket "$TB"; then
    track 2 billable "S3 bucket $TB (trail logs)" retrydel 3 20 del_bucket "$TB" -- q s3api list-buckets --query "Buckets[?Name=='$TB'].Name"
    aws s3api put-bucket-tagging --bucket "$TB" --tagging "TagSet=[{Key=costhound-smoke,Value=$RUN}]"
    aws s3api put-bucket-policy --bucket "$TB" --policy "{\"Version\":\"2012-10-17\",\"Statement\":[
{\"Effect\":\"Allow\",\"Principal\":{\"Service\":\"cloudtrail.amazonaws.com\"},\"Action\":\"s3:GetBucketAcl\",\"Resource\":\"arn:aws:s3:::$TB\",\"Condition\":{\"StringEquals\":{\"aws:SourceAccount\":\"$ACCOUNT\"}}},
{\"Effect\":\"Allow\",\"Principal\":{\"Service\":\"cloudtrail.amazonaws.com\"},\"Action\":\"s3:PutObject\",\"Resource\":\"arn:aws:s3:::$TB/AWSLogs/$ACCOUNT/*\",\"Condition\":{\"StringEquals\":{\"s3:x-amz-acl\":\"bucket-owner-full-control\",\"aws:SourceAccount\":\"$ACCOUNT\"}}}]}"
    local t ok=1
    for t in a b; do
      if try cloudtrail-duplicate aws cloudtrail create-trail --name "cs-$SID-$t" --s3-bucket-name "$TB" --tags-list "Key=costhound-smoke,Value=$RUN" > /dev/null; then
        track 1 billable "CloudTrail trail cs-$SID-$t" aws cloudtrail delete-trail --name "cs-$SID-$t" -- \
          q cloudtrail describe-trails --trail-name-list "cs-$SID-$t" --query 'trailList[].Name'
        try cloudtrail-duplicate aws cloudtrail start-logging --name "cs-$SID-$t" || ok=""
      else ok=""; fi
    done
    # The first by name is the free copy; the other is the paid duplicate.
    [ -z "$ok" ] || expect u1 cloudtrail-duplicate "cs-$SID-b"
  fi

  log "data: log group with a few events (log-ingest)"
  LGI=/costhound-smoke/$RUN/ingest
  maybe 2 billable "log group $LGI" aws logs delete-log-group --log-group-name "$LGI"
  if try log-ingest aws logs create-log-group --log-group-name "$LGI" --tags "costhound-smoke=$RUN"; then
    own_loggroup "$LGI"
    aws logs create-log-stream --log-group-name "$LGI" --log-stream-name smoke
    aws logs put-log-events --log-group-name "$LGI" --log-stream-name smoke \
      --log-events "timestamp=$(date +%s)000,message=costhound-smoke-1" "timestamp=$(date +%s)001,message=costhound-smoke-2" > /dev/null
    expect u1 log-ingest "$LGI"
  fi

  log "data: Lightsail static IP and an 8 GB disk, both attached to nothing"
  # A static IP can't carry tags, and the tag index doesn't see Lightsail: the proof asks by name.
  maybe 1 billable "Lightsail static IP cs-$SID-ip" aws lightsail release-static-ip --static-ip-name "cs-$SID-ip" -- \
    q lightsail get-static-ip --static-ip-name "cs-$SID-ip" --query staticIp.name
  maybe 1 billable "Lightsail disk cs-$SID-disk" aws lightsail delete-disk --disk-name "cs-$SID-disk" -- \
    q lightsail get-disk --disk-name "cs-$SID-disk" --query disk.name
  if try lightsail-waste aws lightsail allocate-static-ip --static-ip-name "cs-$SID-ip" > /dev/null; then
    track 1 billable "Lightsail static IP cs-$SID-ip" aws lightsail release-static-ip --static-ip-name "cs-$SID-ip" -- \
      q lightsail get-static-ip --static-ip-name "cs-$SID-ip" --query staticIp.name
    expect u1 lightsail-waste "cs-$SID-ip"
  fi
  if try lightsail-waste aws lightsail create-disk --disk-name "cs-$SID-disk" --availability-zone "$ZA" --size-in-gb 8 \
    --tags "key=costhound-smoke,value=$RUN" > /dev/null; then
    track 1 billable "Lightsail disk cs-$SID-disk" retrydel 12 10 aws lightsail delete-disk --disk-name "cs-$SID-disk" -- \
      q lightsail get-disk --disk-name "cs-$SID-disk" --query disk.name
    undo 1w waitgone 5 q lightsail get-disk --disk-name "cs-$SID-disk" --query disk.name
    if try lightsail-waste waitfor 5 available q lightsail get-disk --disk-name "cs-$SID-disk" --query disk.state; then
      expect u1 lightsail-waste "cs-$SID-disk"
    fi
  fi
}
mkbucket() {
  if [ "$R" = us-east-1 ]; then
    aws s3api create-bucket --bucket "$1" > /dev/null
  else
    aws s3api create-bucket --bucket "$1" --create-bucket-configuration "LocationConstraint=$R" > /dev/null
  fi
}

finish_data() {
  if [ -n "$API" ]; then
    log "data: waiting for the API Gateway stage cache"
    if try api-cache-unused waitfor 15 AVAILABLE q apigateway get-stage --rest-api-id "$API" --stage-name smoke --query cacheClusterStatus &&
      try api-cache-unused aws apigateway update-stage --rest-api-id "$API" --stage-name smoke \
        --patch-operations 'op=replace,path=/*/*/caching/enabled,value=false' > /dev/null; then
      expect u1 api-cache-unused "$API"
    fi
  fi
  if [ -n "$CACHE" ]; then
    log "data: waiting for the Redis node"
    if try elasticache-extended-support,elasticache-redis-to-valkey,idle-elasticache waitfor 25 available \
      q elasticache describe-cache-clusters --cache-cluster-id "$CACHE" --query 'CacheClusters[0].CacheClusterStatus'; then
      expect u1 elasticache-extended-support "$CACHE"
      expect u1 elasticache-redis-to-valkey "$CACHE"
      soft u0 idle-elasticache "$CACHE" "needs the node's first CPU and command datapoints"
    fi
  fi
}

# ---- rds: slow, so it starts first and is waited for last
PG="" ORPH="" MAZ="" PGV="" MAZ_LATER="" RDS_PW=""
rds_maz() {
  aws rds create-db-instance --db-instance-identifier "cs-$SID-maz" \
    --engine postgres --engine-version "$PGV" --db-instance-class db.t4g.micro --allocated-storage 20 --storage-type gp2 \
    --master-username smoke --master-user-password "$RDS_PW" --backup-retention-period 0 --no-publicly-accessible --multi-az \
    --tags "Key=env,Value=dev" "Key=costhound-smoke,Value=$RUN" > /dev/null
}
# A Free plan account runs two DB instances at once: the PostgreSQL one and the
# one to snapshot. Then the Multi-AZ one is made once the snapshot's source is
# deleted, and the read replica (a third) is refused and reported SKIPPED.
start_rds() {
  local pw out
  if [ -z "$VPC" ]; then
    noplant "$(stage_list rds)" "no default VPC in $R"
    return 0
  fi
  log "rds (started early): PostgreSQL 14 on db.t3.micro, a db.t4g.micro to snapshot, a Multi-AZ db.t4g.micro tagged env=dev"
  pw=$(rand 12)
  RDS_PW=$pw
  local d
  for d in pg orph maz rr; do
    maybe "$([ "$d" = pg ] && echo 2 || echo 1)" billable "RDS instance cs-$SID-$d" aws rds delete-db-instance --db-instance-identifier "cs-$SID-$d" --skip-final-snapshot --delete-automated-backups
  done
  maybe 2 billable "RDS snapshot cs-$SID-orph-snap" aws rds delete-db-snapshot --db-snapshot-identifier "cs-$SID-orph-snap"
  PGV=$(q rds describe-db-engine-versions --engine postgres --engine-version 14 --default-only --query 'DBEngineVersions[0].EngineVersion')
  if try rds-graviton,rds-extended-support,idle-rds-replica aws rds create-db-instance --db-instance-identifier "cs-$SID-pg" \
    --engine postgres --engine-version "$PGV" --db-instance-class db.t3.micro --allocated-storage 20 --storage-type gp2 \
    --master-username smoke --master-user-password "$pw" --backup-retention-period 1 --no-publicly-accessible --no-multi-az \
    --tags "Key=costhound-smoke,Value=$RUN" > /dev/null; then
    PG=cs-$SID-pg
    own_rds 2 "$PG" # after its replica
  fi
  if try rds-orphan-snapshot aws rds create-db-instance --db-instance-identifier "cs-$SID-orph" \
    --engine postgres --engine-version "$PGV" --db-instance-class db.t4g.micro --allocated-storage 20 --storage-type gp2 \
    --master-username smoke --master-user-password "$pw" --backup-retention-period 0 --no-publicly-accessible --no-multi-az \
    --tags "Key=costhound-smoke,Value=$RUN" > /dev/null; then
    ORPH=cs-$SID-orph
    own_rds 1 "$ORPH"
  fi
  chk
  if out=$(trap '' INT TERM HUP; mk rds_maz 2>&1); then
    MAZ=cs-$SID-maz
    own_rds 1 "$MAZ"
  elif [ -n "$ORPH" ] && [[ $out == *InstanceQuotaExceeded* ]]; then
    MAZ_LATER=1
    say "the account runs only two DB instances at once: the Multi-AZ one is made once $ORPH is deleted"
  elif try rds-multiaz-nonprod,idle-rds mk rds_maz; then
    MAZ=cs-$SID-maz
    own_rds 1 "$MAZ"
  fi
}
finish_rds() {
  local RR=""
  [ -n "$PG$ORPH$MAZ$MAZ_LATER" ] || return 0
  if [ -n "$PG" ]; then
    log "rds: waiting for $PG, then its read replica"
    if try rds-graviton,rds-extended-support,idle-rds-replica aws rds wait db-instance-available --db-instance-identifier "$PG"; then
      expect u1 rds-graviton "$PG"
      expect u1 rds-extended-support "$PG"
      if try idle-rds-replica aws rds create-db-instance-read-replica --db-instance-identifier "cs-$SID-rr" \
        --source-db-instance-identifier "$PG" --db-instance-class db.t3.micro --no-publicly-accessible \
        --tags "Key=costhound-smoke,Value=$RUN" > /dev/null; then
        RR=cs-$SID-rr
        own_rds 1 "$RR"
      fi
    fi
  fi
  if [ -n "$ORPH" ]; then
    log "rds: snapshot of $ORPH, then delete $ORPH"
    if try rds-orphan-snapshot aws rds wait db-instance-available --db-instance-identifier "$ORPH" &&
      try rds-orphan-snapshot aws rds create-db-snapshot --db-instance-identifier "$ORPH" --db-snapshot-identifier "$ORPH-snap" \
        --tags "Key=costhound-smoke,Value=$RUN" > /dev/null; then
      track 2 billable "RDS snapshot $ORPH-snap" aws rds delete-db-snapshot --db-snapshot-identifier "$ORPH-snap" -- \
        q rds describe-db-snapshots --db-snapshot-identifier "$ORPH-snap" --query 'DBSnapshots[].DBSnapshotIdentifier'
      undo 2w waitgone 10 q rds describe-db-snapshots --db-snapshot-identifier "$ORPH-snap" --query 'DBSnapshots[].DBSnapshotIdentifier'
      if try rds-orphan-snapshot aws rds wait db-snapshot-available --db-snapshot-identifier "$ORPH-snap"; then
        aws rds delete-db-instance --db-instance-identifier "$ORPH" --skip-final-snapshot --delete-automated-backups > /dev/null
        if try rds-orphan-snapshot aws rds wait db-instance-deleted --db-instance-identifier "$ORPH"; then
          expect u1 rds-orphan-snapshot "$ORPH"
        fi
      fi
    fi
  fi
  if [ -n "$MAZ_LATER" ]; then
    log "rds: Multi-AZ db.t4g.micro tagged env=dev, now that the account has a free instance slot"
    if try rds-multiaz-nonprod,idle-rds mk rds_maz; then
      MAZ=cs-$SID-maz
      own_rds 1 "$MAZ"
    fi
  fi
  if [ -n "$MAZ" ] && try rds-multiaz-nonprod,idle-rds aws rds wait db-instance-available --db-instance-identifier "$MAZ"; then
    expect u1 rds-multiaz-nonprod "$MAZ"
    soft u0 idle-rds "$MAZ" "needs the database's first DatabaseConnections datapoints"
  fi
  if [ -n "$RR" ] && try idle-rds-replica aws rds wait db-instance-available --db-instance-identifier "$RR"; then
    soft u0 idle-rds-replica "$RR" "needs the replica's first DatabaseConnections datapoints"
  fi
}

# ---- eks
EKS=""
start_eks() {
  local ER ERA EVPC ES1 ES2
  log "eks (started early): cluster with no nodes, in its own VPC"
  ER=cs-$SID-eks
  maybe 4 free "IAM role $ER" del_role "$ER" -- q iam get-role --role-name "$ER" --query Role.RoleName
  maybe 1 billable "EKS cluster cs-$SID" aws eks delete-cluster --name "cs-$SID"
  if ! ERA=$(try empty-eks-cluster make_role "$ER" eks.amazonaws.com); then return 0; fi
  own_role "$ER"
  aws iam attach-role-policy --role-name "$ER" --policy-arn arn:aws:iam::aws:policy/AmazonEKSClusterPolicy
  if ! EVPC=$(try empty-eks-cluster q ec2 create-vpc --cidr-block 10.99.0.0/16 \
    --tag-specifications "ResourceType=vpc,Tags=[$TAGS,{Key=Name,Value=cs-$SID-eks}]" --query Vpc.VpcId); then
    return 0
  fi
  own_vpc "$EVPC"
  aws ec2 wait vpc-available --vpc-ids "$EVPC"
  ES1=$(mk q ec2 create-subnet --vpc-id "$EVPC" --cidr-block 10.99.1.0/24 --availability-zone "$ZA" --tag-specifications "ResourceType=subnet,Tags=[$TAGS]" --query Subnet.SubnetId)
  own_subnet "$ES1"
  ES2=$(mk q ec2 create-subnet --vpc-id "$EVPC" --cidr-block 10.99.2.0/24 --availability-zone "$ZB" --tag-specifications "ResourceType=subnet,Tags=[$TAGS]" --query Subnet.SubnetId)
  own_subnet "$ES2"
  # The default Kubernetes version is in standard support ($0.10 an hour); the
  # STANDARD upgrade policy keeps a forgotten cluster out of extended support.
  if try empty-eks-cluster retry 6 10 q eks describe-cluster --name "cs-$SID" --query cluster.name -- aws eks create-cluster --name "cs-$SID" --role-arn "$ERA" \
    --resources-vpc-config "subnetIds=$ES1,$ES2" --upgrade-policy supportType=STANDARD --tags "costhound-smoke=$RUN" > /dev/null; then
    EKS=cs-$SID
    # A cluster still being created can't be deleted yet: the retries wait for it.
    track 1 billable "EKS cluster $EKS" retrydel 40 30 aws eks delete-cluster --name "$EKS" -- \
      q eks describe-cluster --name "$EKS" --query cluster.name
    undo 1w aws eks wait cluster-deleted --name "$EKS"
  fi
}
finish_eks() {
  [ -n "$EKS" ] || return 0
  log "eks: waiting for $EKS to be active"
  if try empty-eks-cluster aws eks wait cluster-active --name "$EKS"; then
    expect u1 empty-eks-cluster "$EKS"
  fi
}

# ---- search
DOMAIN=""
start_search() {
  log "search (started early): OpenSearch 2.3 domain on one t3.small.search"
  maybe 1 billable "OpenSearch domain cs-$SID" aws opensearch delete-domain --domain-name "cs-$SID"
  if try opensearch-extended-support,idle-opensearch aws opensearch create-domain --domain-name "cs-$SID" --engine-version OpenSearch_2.3 \
    --cluster-config InstanceType=t3.small.search,InstanceCount=1 --ebs-options EBSEnabled=true,VolumeType=gp2,VolumeSize=10 \
    --tag-list "Key=costhound-smoke,Value=$RUN" > /dev/null; then
    DOMAIN=cs-$SID
    track 1 billable "OpenSearch domain $DOMAIN" aws opensearch delete-domain --domain-name "$DOMAIN" -- \
      q opensearch describe-domain --domain-name "$DOMAIN" --query DomainStatus.DomainName
    undo 1w waitgone 40 q opensearch describe-domain --domain-name "$DOMAIN" --query DomainStatus.DomainName
  fi
}
finish_search() {
  [ -n "$DOMAIN" ] || return 0
  log "search: waiting for $DOMAIN (15 to 30 minutes)"
  if try opensearch-extended-support,idle-opensearch waitfor 50 False q opensearch describe-domain --domain-name "$DOMAIN" --query DomainStatus.Processing; then
    expect u1 opensearch-extended-support "$DOMAIN"
    soft u0 idle-opensearch "$DOMAIN" "needs the domain's first request and node datapoints"
  fi
}

# ---- scans
scan() { # scan <label> [usage-days, defaults to the number in u0/u1]
  local out=.e2e/real-report-$1.json days=${2:-${1#u}}
  SCAN_STATUS=0
  "$BIN" -profile "$PROFILE" -regions "$R" -json -no-history -no-cost-explorer -usage-days "$days" \
    -snapshot-age 0 -stopped-days 0 -secret-days 0 -min-log-gib 0 -min-ingest-gib 0 -min-usd 0 \
    ${LIC[@]+"${LIC[@]}"} > "$out" 2> "$out.err" || SCAN_STATUS=$?
  expired "$(cat "$out.err")" || true
}
# evaluate <scan> <last try 0|1>: 0 every planted resource seen, 3 only soft
# ones missing, 1 a hard one missing, 2 the report is for another account.
# A resource seen in any try of a scan counts.
evaluate() {
  python3 - "$EXPECTS" "$1" ".e2e/real-report-$1.json" "$ACCOUNT" "$PLAN_WANT" "$2" "$RESULTS" ".e2e/real-seen-$1.txt" << 'PY'
import json, os, re, sys
exp, scan, path, account, plan, last, results, seenf = sys.argv[1:9]
rows = [l.rstrip("\n").split("|", 3) for l in open(exp) if l.strip()]
rows = [r for r in rows if r[0] == scan]
before = set(open(seenf).read().splitlines()) if os.path.exists(seenf) else set()
def no_report(why):
    # On the last try every row an earlier try didn't see is missing, so a
    # scan that never gave a usable report can't end in a pass.
    print(f"   scan {scan}: {why}")
    if last == "1":
        with open(results, "a") as out:
            for _, c, n, w in rows:
                if c + "|" + n in before:
                    out.write(f"{scan}|found|{c}|{n}|\n")
                else:
                    out.write(f"{scan}|missing|{c}|{n}|{why}\n")
    sys.exit(1)
try:
    rep = json.load(open(path))
    if not isinstance(rep, dict):
        raise ValueError("not a JSON object")
except (OSError, ValueError) as e:
    no_report(f"no usable JSON report ({e}); costhound's stderr is in {path}.err")
if rep.get("account") != account:
    print(f"   scan {scan}: the report is for account {rep.get('account')!r}, not {account}: stopping")
    sys.exit(2)
if plan and rep.get("plan") != plan:
    no_report(f"the report's plan is {rep.get('plan')!r}, not {plan}")
found = [(f.get("check"), json.dumps(f)) for f in rep.get("findings") or []]
def seen_now(checks, needle):
    cs = checks.split(",")
    # The needle must stand alone: cs-1-e is not cs-1-e2, /a/b is not /a/b/c.
    pat = re.compile(r"(?<![A-Za-z0-9_-])" + re.escape(needle) + r"(?![A-Za-z0-9_/-])") if needle else None
    return any(c in cs and (pat is None or pat.search(t)) for c, t in found)
ok, hard, soft = [], [], []
for _, checks, needle, why in rows:
    key = checks + "|" + needle
    if key in before or seen_now(checks, needle):
        before.add(key)
        ok.append((checks, needle, why))
    else:
        (soft if why else hard).append((checks, needle, why))
open(seenf, "w").write("\n".join(sorted(before)) + "\n")
print(f"   scan {scan}: {len(ok)} of {len(rows)} planted resources found ({len(found)} findings in the report)")
# Only u0's soft rows wait on CloudWatch; u1's are account state, so they don't earn a retry.
final = last == "1" or not hard and (not soft or scan != "u0")
if final:
    with open(results, "a") as out:
        for c, n, w in ok: out.write(f"{scan}|found|{c}|{n}|\n")
        for c, n, w in hard: out.write(f"{scan}|missing|{c}|{n}|\n")
        for c, n, w in soft: out.write(f"{scan}|notseen|{c}|{n}|{w}\n")
    for s in rep.get("skipped") or []:
        print(f"   costhound could not read {s.get('what')} in {s.get('region')}: {s.get('error')}")
else:
    for c, n, w in hard + soft:
        print(f"   not yet: {c} {n}" + (" (soft)" if w else ""))
sys.exit(1 if hard else 3 if soft and not final else 0)
PY
}
scan_loop() { # scan_loop <u0|u1> <tries>
  local s=$1 tries=$2 n=1 rc
  [ -n "$(grep "^$s|" "$EXPECTS" || true)" ] || return 0
  while :; do
    chk
    log "scan $s (-usage-days ${s#u}), try $n of $tries"
    scan "$s"
    rc=0
    evaluate "$s" "$([ "$n" -ge "$tries" ] && echo 1 || echo 0)" || rc=$?
    if [ $rc -eq 2 ]; then exit 1; fi
    if [ $rc -eq 0 ] || [ "$n" -ge "$tries" ]; then return 0; fi
    n=$((n + 1))
    sleep "$SCAN_WAIT"
  done
}

# ---- fix bundle on real AWS: costhound plan for this run's unattached disk,
# idle IP and empty load balancer only (-only), then each fix's own apply.sh.
# The disk and the load balancer are minutes old, so their fixes stop on the
# one-day guard (exit 4); the IP's fix applies.
# A fix may stop and ask for a decision (exit 4): that's a guard working,
# reported, not a failure. The cleanup deletes whatever is left, the disk's
# backup snapshot included.
fix_bundle() {
  local IDS RESULTS_FIX=() BAD=() d code s disk_code="" disk_note="the disk and the IP are gone on re-check"
  log "fix bundle: plan and apply the fixes for this run's disk, IP and load balancer"
  [ -s .e2e/real-report-u0.json ] || scan u0
  IDS=$(python3 - "$CORE_V" "$CORE_EIP" "$CORE_LB" << 'PY'
import json, sys
vol, eip, lb = sys.argv[1:4]
try:
    r = json.load(open(".e2e/real-report-u0.json"))
except (OSError, ValueError):
    sys.exit(0)
want = {("unattached-ebs", vol), ("idle-ip", eip), ("idle-load-balancer", lb)}
key = {"unattached-ebs": "volume", "idle-ip": "allocation", "idle-load-balancer": "lb_arn"}
print(",".join(f["id"] for f in r.get("findings") or [] if (f["check"], (f.get("facts") or {}).get(key.get(f["check"], "-"))) in want))
PY
  ) || IDS=""
  if [ -z "$IDS" ]; then
    echo "FAIL (fix bundle): the u0 report has no finding for this run's disk, IP or load balancer" >> "$FIXRES"
    return 0
  fi
  rm -rf .e2e/smoke-fixes
  if ! "$BIN" plan -from .e2e/real-report-u0.json -out .e2e/smoke-fixes -only "$IDS" "${LIC[@]}" > .e2e/smoke-plan.txt 2>&1; then
    echo "FAIL (fix bundle): costhound plan failed: $(tail -1 .e2e/smoke-plan.txt)" >> "$FIXRES"
    return 0
  fi
  for d in .e2e/smoke-fixes/*/*/; do
    [ -x "$d/apply.sh" ] || continue
    code=0
    (cd "$d" && COSTHOUND_CONFIRM=yes ./apply.sh) > "$d/apply.log" 2>&1 || code=$?
    RESULTS_FIX+=("$(basename "$d")=$code")
    case "$(basename "$d")" in *-unattached-ebs) disk_code=$code ;; esac
    tail -2 "$d/apply.log" | sed 's/^/    /'
  done
  # Backups the disk fix made before deleting: the cleanup deletes them too.
  for s in $(q ec2 describe-snapshots --owner-ids self --filters "Name=tag:costhound-backup-of,Values=$CORE_V" --query 'Snapshots[].SnapshotId'); do
    own_snapshot "$s"
  done
  # Gone only when AWS says NotFound: a failed or throttled check isn't proof.
  # A disk made in this run is under a day old: its fix asks for a decision
  # (exit 4) and leaves it for the cleanup. Anything else must have deleted it.
  if [ "$disk_code" = 4 ]; then
    disk_note="the disk is under a day old, so its fix waited (the cleanup deletes it); the IP is gone on re-check"
  else
    [ "$(still_there q ec2 describe-volumes --volume-ids "$CORE_V" --query 'Volumes[].VolumeId' > /dev/null; echo $?)" = 1 ] || BAD+=("disk $CORE_V still there")
  fi
  [ "$(still_there q ec2 describe-addresses --allocation-ids "$CORE_EIP" --query 'Addresses[].AllocationId' > /dev/null; echo $?)" = 1 ] || BAD+=("IP $CORE_EIP still allocated")
  if [ ${#BAD[@]} -gt 0 ] || [ ${#RESULTS_FIX[@]} -eq 0 ]; then
    echo "FAIL (fix bundle): ${RESULTS_FIX[*]:-no fixes written}; ${BAD[*]:-}" >> "$FIXRES"
  else
    echo "PASS (fix bundle): ${RESULTS_FIX[*]} (0 = applied, 4 = asked for a decision); $disk_note" >> "$FIXRES"
  fi
}

summary() {
  python3 - "$RESULTS" "$SKIPS" "$FIXRES" "$EXPECTS" "$STAGES" "$STAGE_CHECKS" << 'PY'
import sys
resf, skipf, fixf, expf, stages, table = sys.argv[1:7]
rd = lambda f, n: [l.rstrip("\n").split("|", n) for l in open(f) if l.strip()]
res, skips, exp = rd(resf, 4), rd(skipf, 2), rd(expf, 3)
fix = [l.strip() for l in open(fixf) if l.strip()]
must = []
for line in table.splitlines():
    st, m, _ = line.split("|")
    if st in stages.split(","):
        must += [c for c in m.split() if c not in must]
status = {(r[0], r[2], r[3]): r[1] for r in res}
found = [r for r in res if r[1] == "found"]
missing = [r for r in res if r[1] == "missing"]
notseen = [r for r in res if r[1] == "notseen"]
unchecked = [e for e in exp if (e[0], e[1], e[2]) not in status]
errors = [k for k in skips if k[0] == "error"]
plan_skips = [k for k in skips if k[0] != "error"]
def skipped_as(c, kinds):
    return any(c in k[1].split(",") for k in kinds)
def planted(c, hard):
    return [e for e in exp if c in e[1].split(",") and (not e[3]) == hard]
proven, skipped, unplanted = [], [], []
for c in must:
    rows = planted(c, True)
    if rows:
        if all(status.get((e[0], e[1], e[2])) == "found" for e in rows):
            proven.append(c)
    elif skipped_as(c, errors):
        pass  # listed with the errors
    elif skipped_as(c, plan_skips):
        skipped.append(c)
    else:
        unplanted.append(c)
# Every check a plan, quota or region refusal kept from being proven, must-finds or not.
found_checks = {c for r in found for c in r[2].split(",")}
skipped_all = sorted({c for k in plan_skips for c in k[1].split(",")} - found_checks - set(proven))
for k, c, why in skips:
    print(("SKIPPED (ERROR)" if k == "error" else "SKIPPED (plan, quota or region)") + f": {c}: {why}")
for s, _, c, n, why in notseen:
    print(f"NOT SEEN (soft, {s}): {c} {n}: {why}")
for s, _, c, n, why in missing:
    print(f"MISSING ({s}): {c} {n}" + (f": {why}" if why else ""))
for e in unchecked:
    print(f"UNCHECKED ({e[0]}): {e[1]} {e[2]}: planted, but no scan result was recorded for it")
for c in unplanted:
    print(f"NOT PLANTED: {c}: its stage ran, but nothing planted it and nothing said why")
for f in fix:
    print("SMOKE " + f)
checks = sorted({r[2] for r in found})
bad = missing or errors or unchecked or unplanted or not found or any(f.startswith("FAIL") for f in fix)
counts = (f"{len(found)} planted resources found ({len(checks)} checks), {len(missing)} missing, "
          f"{len(notseen)} soft not seen yet, {len(plan_skips)} skipped by the account, {len(errors)} errors")
if bad:
    print("SMOKE FAIL" + ("" if found else " (no planted resource was found)") +
          f": {len(proven)} of {len(must)} must-finds proven; {counts}")
elif skipped_all or notseen:
    print(f"SMOKE PASS (partial: {len(proven)} of {len(must)} must-finds proven, {len(skipped_all)} skipped): {counts}")
    if skipped:
        print("   must-finds skipped (reasons above): " + ", ".join(skipped))
    if set(skipped_all) - set(skipped):
        print("   other checks skipped: " + ", ".join(c for c in skipped_all if c not in skipped))
    if notseen:
        print("   soft checks not seen yet: " + ", ".join(sorted({r[2] for r in notseen})))
else:
    print(f"SMOKE PASS: {len(proven)} of {len(must)} must-finds proven; {counts}")
sys.exit(1 if bad else 0)
PY
}

# ---- aged: plant checks that need a full usage or age window.
aged_planted() {
  printf 'check=%s|%s|%s\n' "$1" "${AGED_DAYS[$1]}" "$2" >> "$AGEDFILE"
}

plant_aged_api() {
  local check=quiet-api-cache api root
  log "aged: $check (day 1)"
  api=$(try "$check" q apigateway create-rest-api --name "cs-$SID-cache" --endpoint-configuration types=REGIONAL \
    --tags "costhound-smoke=$RUN" --query id)
  local probe=(q apigateway get-rest-api --rest-api-id "$api" --query id)
  track 1 billable "API Gateway REST API $api" retrydel 6 30 aws apigateway delete-rest-api --rest-api-id "$api" -- "${probe[@]}"
  undo 1w waitgone 5 "${probe[@]}"
  root=$(q apigateway get-resources --rest-api-id "$api" --query "items[?path=='/'].id")
  aws apigateway put-method --rest-api-id "$api" --resource-id "$root" --http-method GET --authorization-type AWS_IAM > /dev/null
  aws apigateway put-integration --rest-api-id "$api" --resource-id "$root" --http-method GET --type MOCK \
    --request-templates '{"application/json":"{\"statusCode\": 200}"}' > /dev/null
  try "$check" aws apigateway create-deployment --rest-api-id "$api" --stage-name smoke \
    --cache-cluster-enabled --cache-cluster-size 0.5 > /dev/null
  try "$check" aws apigateway update-stage --rest-api-id "$api" --stage-name smoke \
    --patch-operations 'op=replace,path=/*/*/caching/enabled,value=true' > /dev/null
  try "$check" waitfor 15 AVAILABLE q apigateway get-stage --rest-api-id "$api" --stage-name smoke --query cacheClusterStatus
  aged_planted "$check" "$api"
}

plant_aged_fargate() {
  local check=fargate-oversized name=cs-$SID-fargate vpc subnet sg rt gateway public_ip=DISABLED td
  log "aged: $check (day 1)"
  vpc=$(q ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId')
  if [ -z "$vpc" ] || [ "$vpc" = None ]; then say "Fargate needs a default VPC for the image pull"; return 1; fi
  subnet=$(q ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc" Name=default-for-az,Values=true \
    --query 'sort_by(Subnets,&AvailabilityZone)[0].SubnetId')
  if [ -z "$subnet" ] || [ "$subnet" = None ]; then say "Fargate needs a subnet in the default VPC"; return 1; fi
  sg=$(q ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc" Name=group-name,Values=default --query 'SecurityGroups[0].GroupId')
  rt=$(q ec2 describe-route-tables --filters "Name=association.subnet-id,Values=$subnet" --query 'RouteTables[0].RouteTableId')
  if [ -z "$rt" ] || [ "$rt" = None ]; then
    rt=$(q ec2 describe-route-tables --filters "Name=vpc-id,Values=$vpc" Name=association.main,Values=true --query 'RouteTables[0].RouteTableId')
  fi
  gateway=$(q ec2 describe-route-tables --route-table-ids "$rt" \
    --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0' && State=='active'].GatewayId")
  # Public ECR needs egress. An Internet Gateway route needs a public IPv4;
  # a subnet with private egress (for example through NAT) does not.
  if [[ $gateway == igw-* ]]; then public_ip=ENABLED; fi

  local cluster_probe=(q ecs describe-clusters --clusters "$name" --query "clusters[?status!='INACTIVE'].clusterName")
  local service_probe=(q ecs describe-services --cluster "$name" --services "$name" --query "services[?status!='INACTIVE'].serviceName")
  try "$check" ecs_role
  maybe 2 free "ECS cluster $name" aws ecs delete-cluster --cluster "$name" -- "${cluster_probe[@]}"
  try "$check" aws ecs create-cluster --cluster-name "$name" --tags "key=costhound-smoke,value=$RUN" > /dev/null
  track 2 free "ECS cluster $name" retrydel 12 10 aws ecs delete-cluster --cluster "$name" -- "${cluster_probe[@]}"
  # The task's shell expands its own PID variable.
  # shellcheck disable=SC2016
  td=$(mk q ecs register-task-definition --family "$name" --network-mode awsvpc --requires-compatibilities FARGATE --cpu 512 --memory 1024 \
    --container-definitions '[{"name":"light-load","image":"public.ecr.aws/docker/library/busybox:1.37","command":["sh","-c","while :; do yes >/dev/null & p=$!; sleep 1; kill \"$p\"; wait \"$p\" 2>/dev/null || :; sleep 19; done"],"essential":true}]' \
    --tags "key=costhound-smoke,value=$RUN" --query taskDefinition.taskDefinitionArn)
  track 2 free "ECS task definition $td" del_taskdef "$td" -- \
    q ecs list-task-definitions --family-prefix "$name" --status ACTIVE --query 'taskDefinitionArns[]'
  maybe 1 billable "ECS service $name" aws ecs delete-service --cluster "$name" --service "$name" --force -- "${service_probe[@]}"
  try "$check" retry_on "Unable to assume the service linked role" 12 10 \
    aws ecs create-service --cluster "$name" --service-name "$name" --task-definition "$td" --desired-count 1 --launch-type FARGATE \
    --network-configuration "awsvpcConfiguration={subnets=[$subnet],securityGroups=[$sg],assignPublicIp=$public_ip}" \
    --tags "key=costhound-smoke,value=$RUN" > /dev/null
  track 1 billable "ECS service $name" aws ecs delete-service --cluster "$name" --service "$name" --force -- "${service_probe[@]}"
  undo 1w aws ecs wait services-inactive --cluster "$name" --services "$name"
  try "$check" aws ecs wait services-stable --cluster "$name" --services "$name"
  aged_planted "$check" "$name"
}

plant_aged_alb() {
  local check=quiet-load-balancer name=cs-$SID-alb za zb vpc sub1 sub2 lb tg ips ip n
  log "aged: $check (day 1)"
  read -r za zb <<< "$(q ec2 describe-availability-zones --filters Name=zone-type,Values=availability-zone Name=state,Values=available \
    --query 'sort(AvailabilityZones[].ZoneName)[0:2]')"
  if [ -z "$zb" ]; then say "The internal ALB needs two availability zones"; return 1; fi
  vpc=$(try "$check" q ec2 create-vpc --cidr-block 10.97.0.0/16 --tag-specifications "ResourceType=vpc,Tags=[$TAGS]" --query Vpc.VpcId)
  own_vpc "$vpc"
  aws ec2 wait vpc-available --vpc-ids "$vpc"
  sub1=$(mk q ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.97.1.0/24 --availability-zone "$za" \
    --tag-specifications "ResourceType=subnet,Tags=[$TAGS]" --query Subnet.SubnetId)
  own_subnet "$sub1"
  sub2=$(mk q ec2 create-subnet --vpc-id "$vpc" --cidr-block 10.97.2.0/24 --availability-zone "$zb" \
    --tag-specifications "ResourceType=subnet,Tags=[$TAGS]" --query Subnet.SubnetId)
  own_subnet "$sub2"
  local lb_probe=(q elbv2 describe-load-balancers --names "$name" --query 'LoadBalancers[].LoadBalancerName')
  maybe 1 billable "load balancer $name" del_aged_alb "$name" -- "${lb_probe[@]}"
  lb=$(try "$check" q elbv2 create-load-balancer --name "$name" --scheme internal --type application --subnets "$sub1" "$sub2" \
    --tags "Key=costhound-smoke,Value=$RUN" --query 'LoadBalancers[0].LoadBalancerArn')
  track 1 billable "load balancer $name" aws elbv2 delete-load-balancer --load-balancer-arn "$lb" -- \
    q elbv2 describe-load-balancers --load-balancer-arns "$lb" --query 'LoadBalancers[].LoadBalancerName'
  undo 1w aws elbv2 wait load-balancers-deleted --load-balancer-arns "$lb"
  try "$check" aws elbv2 wait load-balancer-available --load-balancer-arns "$lb"
  tg=$(mk q elbv2 create-target-group --name "$name" --target-type ip --protocol HTTP --port 80 --vpc-id "$vpc" \
    --tags "Key=costhound-smoke,Value=$RUN" --query 'TargetGroups[0].TargetGroupArn')
  track 2 free "target group $name" retrydel 12 5 aws elbv2 delete-target-group --target-group-arn "$tg" -- \
    q elbv2 describe-target-groups --target-group-arns "$tg" --query 'TargetGroups[].TargetGroupName'
  ips=$(q ec2 describe-network-interfaces --filters "Name=subnet-id,Values=$sub1" --query 'NetworkInterfaces[].PrivateIpAddresses[].PrivateIpAddress')
  # This isolated subnet has only the ALB's ENIs. Pick an unassigned address.
  for n in {250..4}; do
    ip=10.97.1.$n
    if [[ " ${ips//$'\t'/ } " != *" $ip "* ]]; then break; fi
    ip=""
  done
  [ -n "$ip" ] || { say "No unassigned address for the ALB target"; return 1; }
  aws elbv2 register-targets --target-group-arn "$tg" --targets "Id=$ip" > /dev/null
  aws elbv2 create-listener --load-balancer-arn "$lb" --protocol HTTP --port 80 --default-actions "Type=forward,TargetGroupArn=$tg" > /dev/null
  aged_planted "$check" "$name"
}

plant_aged_pc() {
  local check=idle-provisioned-concurrency
  local role=cs-$SID-aged-lambda fn=cs-$SID-pc arn version zip=.e2e/smoke-aged-$RUN.zip
  local fn_probe=(q lambda get-function --function-name "$fn" --query Configuration.FunctionName)
  log "aged: $check (day 1)"
  maybe 4 free "IAM role $role" del_role "$role" -- q iam get-role --role-name "$role" --query Role.RoleName
  arn=$(try idle-provisioned-concurrency make_role "$role" lambda.amazonaws.com)
  own_role "$role"
  python3 - "$zip" << 'PYZIP'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("smoke.py", "def handler(event, context):\n    return 1\n")
PYZIP
  maybe 1 free "Lambda function $fn" aws lambda delete-function --function-name "$fn" -- "${fn_probe[@]}"
  try idle-provisioned-concurrency retry 6 10 "${fn_probe[@]}" -- \
    aws lambda create-function --function-name "$fn" --runtime python3.12 --architectures x86_64 \
    --role "$arn" --handler smoke.handler --timeout 10 --memory-size 128 --zip-file "fileb://$zip" \
    --tags "costhound-smoke=$RUN" > /dev/null
  track 1 free "Lambda function $fn" retrydel 12 5 aws lambda delete-function --function-name "$fn" -- "${fn_probe[@]}"
  try idle-provisioned-concurrency aws lambda wait function-active-v2 --function-name "$fn"
  version=$(try idle-provisioned-concurrency q lambda publish-version --function-name "$fn" --query Version)
  [[ $version =~ ^[1-9][0-9]*$ ]] || { say "Lambda returned an invalid published version"; return 1; }

  local pc_probe=(q lambda get-provisioned-concurrency-config --function-name "$fn" --qualifier "$version" --query Status)
  # Delete PC before the function (phase 1, newer first within the phase).
  maybe 1 billable "Lambda provisioned concurrency $fn:$version" \
    aws lambda delete-provisioned-concurrency-config --function-name "$fn" --qualifier "$version" -- "${pc_probe[@]}"
  local err
  if ! err=$(mk aws lambda put-provisioned-concurrency-config \
    --function-name "$fn" --qualifier "$version" --provisioned-concurrent-executions 1 2>&1 > /dev/null); then
    if expired "$err"; then chk; fi
    if [[ ${err,,} == *unreservedconcurrentexecution* || ${err,,} == *"unreserved concurrent execution"* ||
      ${err,,} == *"unreserved concurrency"* ]] || refused "$err"; then
      noplant "$check" "$(last_line "$err")"
      echo "skip=$check" >> "$AGEDFILE"
      return 0
    fi
    say "$err"
    return 1
  fi
  track 1 billable "Lambda provisioned concurrency $fn:$version" \
    aws lambda delete-provisioned-concurrency-config --function-name "$fn" --qualifier "$version" -- "${pc_probe[@]}"
  undo 1w waitgone 5 "${pc_probe[@]}"
  try idle-provisioned-concurrency waitfor 10 READY "${pc_probe[@]}"
  aged_planted "$check" "$fn:$version"
}

plant_aged() {
  local alarm=cs-$SID-orphan gone='i-00000000000000000' table=cs-$SID-stale
  local alarm_probe=(q cloudwatch describe-alarms --alarm-names "$alarm" --query 'MetricAlarms[].AlarmName')
  local table_probe=(q dynamodb describe-table --table-name "$table" --query Table.TableName)
  printf '# aged plant for %s\nformat=2\nrun=%s\naccount=%s\nregion=%s\n' "$RUN" "$RUN" "$ACCOUNT" "$R" > "$AGEDFILE"
  plant_aged_fargate
  plant_aged_alb
  plant_aged_api

  log "aged: orphan-alarm (day ${AGED_DAYS[orphan-alarm]})"
  # PutMetricAlarm starts in INSUFFICIENT_DATA. This valid-looking ID has no metrics.
  maybe 1 free "CloudWatch alarm $alarm" aws cloudwatch delete-alarms --alarm-names "$alarm" -- "${alarm_probe[@]}"
  try orphan-alarm mk aws cloudwatch put-metric-alarm --alarm-name "$alarm" \
    --namespace AWS/EC2 --metric-name CPUUtilization --statistic Average \
    --period 60 --evaluation-periods 1 --threshold 80 \
    --comparison-operator GreaterThanThreshold \
    --dimensions "Name=InstanceId,Value=$gone" --treat-missing-data missing \
    --tags "Key=costhound-smoke,Value=$RUN" > /dev/null
  track 1 free "CloudWatch alarm $alarm" aws cloudwatch delete-alarms --alarm-names "$alarm" -- "${alarm_probe[@]}"
  aged_planted orphan-alarm "$alarm"

  log "aged: dynamodb-stale-ondemand (day ${AGED_DAYS[dynamodb-stale-ondemand]})"
  maybe 1 free "DynamoDB table $table" aws dynamodb delete-table --table-name "$table" -- "${table_probe[@]}"
  try dynamodb-stale-ondemand aws dynamodb create-table --table-name "$table" \
    --attribute-definitions AttributeName=k,AttributeType=S --key-schema AttributeName=k,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST --tags "Key=costhound-smoke,Value=$RUN" > /dev/null
  track 1 free "DynamoDB table $table" retrydel 20 15 aws dynamodb delete-table --table-name "$table" -- "${table_probe[@]}"
  undo 1w aws dynamodb wait table-not-exists --table-name "$table"
  try dynamodb-stale-ondemand aws dynamodb wait table-exists --table-name "$table"
  aged_planted dynamodb-stale-ondemand "$table"

  plant_aged_pc

  # Commit the record only after every resource is ready and its undo was written.
  chk
  echo "planted=$(date +%s)" >> "$AGEDFILE"
}

check_aged_run() {
  local check days label scan_failed=0 report record_dir=${AGEDFILE%/*}
  local found=0 result needle
  LEAVE=1
  for days in "${AGED_WINDOWS[@]}"; do
    label=$AGED_SCAN-$days
    for check in "${AGED_DUE[@]}"; do
      [ "${AGED_DAYS[$check]}" -ne "$days" ] || expect "$label" "$check" "${AGED_NEEDLES[$check]}"
    done
    if ! grep -q "^$label|" "$EXPECTS"; then continue; fi
    log "scan aged (-usage-days $days)"
    scan "$label" "$days"
    report=.e2e/real-report-$label.json
    if [[ ! $record_dir -ef .e2e ]]; then cp -- "$report" "$report.err" "$record_dir/"; fi
    echo "   report: $record_dir/${report##*/}"
    chk
    evaluate "$label" 1 || scan_failed=1
    if [ "$SCAN_STATUS" -ne 0 ]; then
      echo "   costhound exited $SCAN_STATUS (see $record_dir/${report##*/}.err)"
      scan_failed=1
    fi
  done
  log "result (aged)"
  while IFS='|' read -r _ result check needle _; do
    case "$result" in
      found) echo "FIRED: $check $needle"; found=$((found + 1)) ;;
      missing) echo "MISSING (due but not found): $check $needle" ;;
    esac
  done < "$RESULTS"
  if [ "$scan_failed" -ne 0 ] || [ "$found" -ne "${#AGED_DUE[@]}" ]; then
    echo "SMOKE FAIL (aged): $found of ${#AGED_DUE[@]} due checks found"
    return 1
  fi
  echo "SMOKE PASS (aged): $found due checks found"
  if [ -n "$KEEP_LATER" ] && [ "$AGE" -lt "${AGED_WINDOWS[-1]}" ]; then
    for check in "${AGED_DUE[@]}"; do
      needle=${AGED_NEEDLES[$check]}
      case "$check" in
        quiet-api-cache) label="API Gateway REST API $needle" ;;
        fargate-oversized) label="ECS service $needle" ;;
        quiet-load-balancer) label="load balancer $needle" ;;
        idle-provisioned-concurrency) label="Lambda provisioned concurrency $needle" ;;
        *) continue ;; # The alarm and the empty table are free.
      esac
      PRUNE_LABELS[$label]=1
    done
    PRUNE=1
  fi
  LEAVE=0
}
save_aged_file() {
  local source=$1 dest=$RECORD_DIR/${1##*/} tmp
  tmp=$(mktemp "$dest.XXXXXX")
  if ! cp -- "$source" "$tmp" || ! mv -f -- "$tmp" "$dest"; then
    rm -f -- "$tmp"
    return 1
  fi
}

# ---- the run
if [ -n "$AGED" ]; then
  plant_aged
  save_aged_file "$UNDOFILE"
  save_aged_file "$AGEDFILE"
  UNDOFILE=$RECORD_DIR/${UNDOFILE##*/} AGEDFILE=$RECORD_DIR/${AGEDFILE##*/}
  LEAVE=1
  log "aged plant finished; resources left running"
elif [ -n "$CHECK_AGED" ]; then
  check_aged_run
else
  # Slow resources first, waited for last
  for step in start_rds start_eks start_search start_data stage_core stage_network stage_compute stage_data \
    finish_data finish_rds finish_eks finish_search finish_compute; do
    chk
    if has "${step#*_}"; then "$step"; fi
  done

  # Metric-driven checks get more tries while CloudWatch publishes first datapoints.
  SCAN_WAIT=${SMOKE_SCAN_WAIT:-150}
  U0_TRIES=2
  for s in network compute data rds search; do
    if has "$s"; then U0_TRIES=6; fi
  done
  scan_loop u0 "${SMOKE_SCAN_TRIES:-$U0_TRIES}"
  scan_loop u1 3
  if has core && [ -n "$KEY" ] && [ -n "$CORE_V" ] && [ -n "$CORE_EIP" ] && [ -n "$CORE_LB" ]; then
    fix_bundle
  fi
  echo "reports: .e2e/real-report-u0.json and .e2e/real-report-u1.json"
  log "result"
  summary
fi
