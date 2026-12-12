#!/usr/bin/env bash
# Real-GCP smoke test. Creates small "waste" resources in YOUR project, runs
# costhound without a key, checks it finds and prices each one, then deletes
# everything it created, even if a step fails. Which of the 86 GCP checks a
# real project can prove, and why the rest can't: docs/gcp-real-coverage.md.
#
# Usage (COSTHOUND_SMOKE_CONFIRM=<project-id> in front of each, or it only
# prints the plan and the cost and stops: nothing is turned on or created):
#   scripts/real-gcp-smoke.sh <project-id> [region] [zone] [--stage compute|sql|gke|all]
#   scripts/real-gcp-smoke.sh <project-id> [region] [zone] --aged
#   scripts/real-gcp-smoke.sh <project-id> --check-aged [--keep]
# Defaults: region us-central1, zone <region>-a, stage compute. The binary is
# bin/costhound; COSTHOUND_BIN=/path/to/costhound picks another one (a relative
# path counts from the repo root).
#
# Run it inside tmux or screen: a closed terminal or a dropped SSH session
# must not cut a 40 minute stage or its cleanup. During cleanup Ctrl-C is
# ignored, by the gcloud calls it starts too, so a slow delete can't be
# skipped: let it finish.
#
# Login: only the separate gcloud folder ~/.config/gcloud-costhound is used
# (gcloud auth login and gcloud auth application-default login, both run with
# CLOUDSDK_CONFIG pointing at it), never your everyday ~/.config/gcloud. The
# script stops before it creates anything if CLOUDSDK_CONFIG points elsewhere,
# if any other CLOUDSDK_* variable is set (those can switch the account or the
# project), if the folder's active account has no login in that folder or is
# also the active account of the everyday folder, or if the project can't be
# read with it.
#
# The stages. Each one plants, scans, checks, and deletes before the next one
# starts; each turns on only the APIs it needs. Prices are the list prices in
# costhound's own snapshot (us-central1, read from Google's catalog on
# 2026-11-29; free tiers and credits not counted).
#
# compute (Compute Engine API; about 15 minutes, $0.08 an hour, about 2 cents):
#   <run>-ip, <run>-gip  static IPv4 attached to nothing,       gcp-unused-public-ip
#                        regional and global
#   <run>-vm             stopped e2-micro keeping the static    gcp-public-ipv4-in-use
#                        IPv4 <run>-vmip
#   <run>-mig            managed instance group, one running    gcp-spot-candidate-nonprod
#                        on-demand e2-micro labelled env=dev,
#                        no public IP
#   <run>-rsv            reservation for one e2-micro nothing   gcp-unused-reservation
#                        uses (skipped if not allowed)
#   <run>-fr             classic global HTTP rule whose         gcp-idle-http-forwarding-rule
#                        backend service <run>-bs is empty
#
# sql (Cloud SQL Admin API; 35 to 50 minutes, $0.18 an hour, about 15 cents):
#   <run>-ha    PostgreSQL 14, regional (HA), 1 vCPU, labelled  gcp-cloudsql-ha-nonprod and
#               env=dev                                         gcp-cloudsql-extended-support
#                                                               (a forecast, no price, until
#                                                               2027-02-01)
#   <run>-off   PostgreSQL 14 db-f1-micro, 10 GiB HDD, stopped  gcp-stopped-cloudsql-storage
#   <run>-old   MySQL 5.7 db-f1-micro (skipped if Google no     gcp-cloudsql-extended-support
#               longer creates that version)                    (priced)
#
# gke (Kubernetes Engine API and Compute Engine API; 30 to 40 minutes, $0.29
# an hour, about 20 cents; 6 of the trial's 8 cores for a few minutes):
#   <run>-gke-r  regional Standard cluster on the Extended      gcp-empty-gke-regional and
#                channel, made with 1 node, resized to 0        gcp-gke-extended-support
#                                                               (forecast or priced, only
#                                                               for versions 1.32 to 1.35)
#   <run>-gke-z  zonal Standard cluster labelled env=dev,       gcp-spot-candidate-nonprod
#                2 on-demand e2-medium nodes
#   If Google has already moved the Extended channel's version past standard
#   support, the regional cluster also bills the $0.50 an hour extended fee.
#
# all = compute, sql, gke: about 1.5 hours and under 50 cents.
#
# --aged plants what only counts after days and LEAVES IT RUNNING (about $0.31
# a day at list prices, about $5 for the 16 days the slowest check needs):
#   <run>-disk   10 GiB pd-standard attached to nothing         gcp-unattached-disk      (7 days)
#   <run>-off    stopped e2-micro, no public IP                 gcp-retained-disk        (7 days,
#                                                               never priced)
#   <run>-snap, <run>-img, <run>-mimg   snapshot, image and     gcp-old-snapshot,        (1 day,
#                machine image of that VM                       gcp-old-custom-image,    -snapshot-age 1)
#                                                               gcp-old-machine-image
#   <run>-ssd    10 GiB pd-ssd data disk on the running         gcp-idle-ssd-to-balanced (16 days)
#                e2-micro <run>-run (no public IP)
#   <run>-<project>  multi-region US bucket labelled env=dev    gcp-multiregion-bucket-nonprod
#                with 8 MiB in it                               (4 days)
# --check-aged scans, checks whatever is old enough by then, and then deletes
# it all; with --keep it only scans, so you can look in on day 2, 8 and 16.
# Before day 1 nothing is old enough: it says so and neither scans nor deletes.
#
# The last lines are the verdict: SMOKE PASS with the number of resources found
# and the checks proven, then "NOT proven in this run" with everything that
# was skipped (a reservation or a MySQL 5.7 instance Google refused, a GKE
# version outside the check's window, an aged check that is too early).
# The run is remembered in .e2e/real-gcp-aged.state; the days count from the
# moment the planting finished.
#
# What it turns on and what stays: an API a stage needs and finds off is turned
# on (gcloud services enable) and left on. An API with nothing in it costs
# nothing, turning it off again could break whatever else the project has
# started to use, and the next run needs it; the last lines print the command
# to turn it off yourself. Turning on Compute Engine makes Google create the
# "default" network with its firewall rules and the default Compute service
# account: both are free and stay. The VM, cluster and aged stages need that
# default network: if it isn't there two or three minutes after the API came
# on, the run fails (it is never skipped quietly).
#
# How a run's resources are marked: every name starts with the run ID, and
# everything gcloud can label carries costhound-smoke=<run> (VMs, templates,
# disks, snapshots, images, Cloud SQL instances, clusters and their nodes, the
# bucket). gcloud can't label an address, a reservation, a machine image or the
# load balancer parts when it creates them. Cleanup lists every kind by name
# prefix or label and deletes what it finds, then lists again to prove it.
set -euo pipefail
cd "$(dirname "$0")/.."

USAGE="usage: COSTHOUND_SMOKE_CONFIRM=<project-id> $0 <project-id> [region] [zone] [--stage compute|sql|gke|all | --aged | --check-aged [--keep]]"
MODE=smoke STAGE=compute KEEP=0 POS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --stage)
      STAGE=${2:?$USAGE}
      shift
      ;;
    --stage=*) STAGE=${1#--stage=} ;;
    --aged) MODE=aged ;;
    --check-aged) MODE=check-aged ;;
    --keep) KEEP=1 ;;
    -*)
      echo "$USAGE" >&2
      exit 2
      ;;
    *) POS+=("$1") ;;
  esac
  shift
done
PROJECT=${POS[0]:?$USAGE}
R=${POS[1]:-us-central1}
Z=${POS[2]:-$R-a}
BIN=${COSTHOUND_BIN:-bin/costhound}
GDIR=$HOME/.config/gcloud-costhound
ADC=$GDIR/application_default_credentials.json
STATE=.e2e/real-gcp-aged.state
log() { printf '\n== %s\n' "$*"; }
stop() { echo "$*: stopping, nothing was created" >&2; exit 1; }

[[ $PROJECT =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || stop "'$PROJECT' is not a GCP project ID"
case "$STAGE" in
  compute | sql | gke) STAGES=("$STAGE") ;;
  all) STAGES=(compute sql gke) ;;
  *) stop "'$STAGE' is not a stage (compute, sql, gke, all)" ;;
esac
[ "$KEEP" = 0 ] || [ "$MODE" = check-aged ] || stop "--keep only goes with --check-aged"
PLANTED=0
case "$MODE" in
  smoke) RUN=cs-smoke-$(date +%s) ;;
  aged)
    [ ! -e "$STATE" ] || stop "an aged run is already planted ($STATE): finish it with --check-aged first"
    RUN=cs-aged-$(date +%s)
    ;;
  check-aged)
    [ -f "$STATE" ] || stop "no $STATE: nothing was planted with --aged from this folder"
    # Read as plain text, never run as shell.
    sval() { sed -n "s/^$1=//p" "$STATE" | head -1; }
    RUN=$(sval run) R=$(sval region) Z=$(sval zone) PLANTED=$(sval planted)
    [ "$(sval project)" = "$PROJECT" ] || stop "$STATE is for project $(sval project), not $PROJECT"
    [[ $RUN =~ ^cs-aged-[0-9]+$ && $PLANTED =~ ^[0-9]+$ ]] || stop "$STATE is damaged"
    ;;
esac
[[ $R =~ ^[a-z]+-[a-z]+[0-9]+$ ]] || stop "'$R' is not a GCP region"
[[ $Z == "$R"-[a-z] ]] || stop "zone '$Z' is not in region $R"
[ -x "$BIN" ] || { echo "no costhound binary at $BIN: make build, or set COSTHOUND_BIN" >&2; exit 1; }

# --- the login guard: only the separate folder, only its own account ---
if [ -n "${CLOUDSDK_CONFIG:-}" ] && [ "${CLOUDSDK_CONFIG%/}" != "$GDIR" ]; then
  stop "CLOUDSDK_CONFIG is $CLOUDSDK_CONFIG, not $GDIR"
fi
OTHER=$(env | grep -E '^CLOUDSDK_' | grep -v -E '^CLOUDSDK_(CONFIG|PYTHON[A-Z_]*)=' | cut -d= -f1 | tr '\n' ' ' || true)
[ -z "$OTHER" ] || stop "unset ${OTHER% } first (they can switch the gcloud account or project)"
if [ -n "${GOOGLE_APPLICATION_CREDENTIALS:-}" ] && [ "$GOOGLE_APPLICATION_CREDENTIALS" != "$ADC" ]; then
  stop "GOOGLE_APPLICATION_CREDENTIALS is $GOOGLE_APPLICATION_CREDENTIALS, not $ADC"
fi
[ -d "$GDIR" ] || stop "no gcloud folder $GDIR (CLOUDSDK_CONFIG=$GDIR gcloud auth login)"
[ "$(realpath "$GDIR")" != "$(realpath -m "$HOME/.config/gcloud")" ] || stop "$GDIR is the everyday gcloud folder"
[ -f "$ADC" ] || stop "no login file $ADC (CLOUDSDK_CONFIG=$GDIR gcloud auth application-default login)"
# The file's type only: its contents are never printed.
[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("type",""))' "$ADC" 2> /dev/null)" = "authorized_user" ] ||
  stop "$ADC is not a user login (gcloud auth application-default login)"
export CLOUDSDK_CONFIG=$GDIR GOOGLE_APPLICATION_CREDENTIALS=$ADC
[ "$CLOUDSDK_CONFIG" = "$GDIR" ] || stop "CLOUDSDK_CONFIG did not stick"

ACCOUNT=$(gcloud config get-value account 2> /dev/null || true)
[ -n "$ACCOUNT" ] || stop "no active account in $GDIR (CLOUDSDK_CONFIG=$GDIR gcloud auth login)"
gcloud auth list --format='value(account)' 2> /dev/null | grep -qxF "$ACCOUNT" ||
  stop "the active account $ACCOUNT has no login in $GDIR"
# The everyday folder's active account, read from its files (gcloud is never
# run on that folder): the smoke test must not run as that one.
EVERYDAY=""
if [ -f "$HOME/.config/gcloud/active_config" ]; then
  EVERYDAY=$(sed -n 's/^account *= *//p' "$HOME/.config/gcloud/configurations/config_$(cat "$HOME/.config/gcloud/active_config")" 2> /dev/null | head -1 || true)
fi
[ "$ACCOUNT" != "$EVERYDAY" ] || stop "the active account in $GDIR is also the everyday gcloud account"
# From here every gcloud call is pinned to that folder, account and project.
export CLOUDSDK_CORE_ACCOUNT=$ACCOUNT CLOUDSDK_CORE_PROJECT=$PROJECT CLOUDSDK_CORE_DISABLE_PROMPTS=1
g() { gcloud "$@" --project "$PROJECT" --quiet; }

SEEN=$(g projects describe "$PROJECT" --format='value(projectId,lifecycleState)' 2>&1) ||
  stop "account $ACCOUNT can't read project $PROJECT ($SEEN)"
[ "$SEEN" = "$PROJECT"$'\t'"ACTIVE" ] || stop "project $PROJECT answered '$SEEN', not an active project of that ID"
APIS_ON=$(g services list --enabled --format='value(config.name)') || stop "can't list the project's APIs"

# What this run touches: the APIs it needs and the kinds cleanup has to list.
USE_COMPUTE=0 USE_SQL=0 USE_GKE=0 USE_GCS=0 NEED=()
if [ "$MODE" = smoke ]; then
  for s in "${STAGES[@]}"; do
    case "$s" in
      compute) USE_COMPUTE=1 ;;
      sql) USE_SQL=1 ;;
      gke) USE_COMPUTE=1 USE_GKE=1 ;;
    esac
  done
else
  USE_COMPUTE=1 USE_GCS=1
fi
[ "$USE_COMPUTE" = 0 ] || NEED+=(compute.googleapis.com)
[ "$USE_SQL" = 0 ] || NEED+=(sqladmin.googleapis.com)
[ "$USE_GKE" = 0 ] || NEED+=(container.googleapis.com)
[ "$USE_GCS" = 0 ] || NEED+=(storage.googleapis.com)
TURN_ON=()
for a in "${NEED[@]}"; do
  grep -qxF "$a" <<< "$APIS_ON" || TURN_ON+=("$a")
done

# --- the plan and the cost, before anything changes ---
cat << EOF

Real-GCP smoke test
  project  $PROJECT
  account  $ACCOUNT (gcloud folder $GDIR)
  place    region $R, zone $Z
  run      $RUN
  binary   $BIN

EOF
if [ ${#TURN_ON[@]} -gt 0 ]; then
  echo "It will TURN ON and leave on: ${TURN_ON[*]}"
  case " ${TURN_ON[*]} " in *" compute.googleapis.com "*)
    echo "  (Google then creates the free default network and default service account, which stay)"
    ;;
  esac
else
  echo "Every API it needs is already on: ${NEED[*]}"
fi
case "$MODE" in
  smoke)
    echo "Stages, one after the other; each is scanned, checked and deleted before the next:"
    for s in "${STAGES[@]}"; do
      case "$s" in
        compute) echo "  compute  3 static IPv4, 2 e2-micro VMs (one stopped, one in a managed group without a public IP), a reservation, a classic HTTP load balancer with no backends: about 15 minutes, \$0.08 an hour, about 2 cents" ;;
        sql) echo "  sql      3 Cloud SQL instances (PostgreSQL 14 regional 1 vCPU; PostgreSQL 14 db-f1-micro, then stopped; MySQL 5.7 db-f1-micro): 35 to 50 minutes, \$0.18 an hour, about 15 cents" ;;
        gke) echo "  gke      2 GKE Standard clusters (regional on the Extended channel, resized to 0 nodes; zonal with 2 e2-medium nodes): 30 to 40 minutes, \$0.29 an hour, about 20 cents (\$0.50 an hour more if the Extended channel's version is already past standard support)" ;;
      esac
    done
    echo "Then it deletes everything it created and lists the project to prove it."
    echo "Costs are list prices; the whole of --stage all stays under 50 cents."
    ;;
  aged)
    cat << EOF
It will create and LEAVE RUNNING until you run --check-aged:
  1 running e2-micro (no public IP) with a 10 GiB pd-ssd data disk
  1 stopped e2-micro (no public IP), 1 unattached 10 GiB pd-standard disk
  1 snapshot, 1 image and 1 machine image of the stopped VM
  1 multi-region US bucket with 8 MiB in it
Cost at list prices: about \$0.31 a day (\$0.20 of it the running e2-micro),
about \$5 for the 16 days the slowest check needs. Nothing is scanned today.
EOF
    ;;
  check-aged)
    AGE=$((($(date +%s) - PLANTED) / 86400))
    echo "The aged run $RUN is $AGE whole days old. Old enough to be checked from day:"
    echo "  1 snapshot, image, machine image; 4 bucket; 7 the two disks; 16 the pd-ssd disk"
    if [ "$AGE" -lt 1 ]; then
      echo "Nothing is old enough yet: it will say so and stop, without scanning or deleting."
    elif [ "$KEEP" = 1 ]; then
      echo "It will scan and check, and leave everything running (--keep)."
    else
      echo "It will scan and check, then DELETE everything the aged run created."
      [ "$AGE" -ge 16 ] || echo "  Deleting before day 16 means the later checks are never proven: add --keep to only look."
    fi
    ;;
esac
if [ "${COSTHOUND_SMOKE_CONFIRM:-}" != "$PROJECT" ]; then
  printf '\nNothing was turned on, created or deleted. To run it for real, put this in front:\n  COSTHOUND_SMOKE_CONFIRM=%s\n' "$PROJECT"
  exit 2
fi

mkdir -p .e2e
EXPECTS=.e2e/real-gcp-expect.txt
: > "$EXPECTS"
# priced: must be reported with a price above zero. any: must be reported (a
# forecast or a few MiB has no price worth checking).
expect() { echo "$1|$2|${3:-priced}" >> "$EXPECTS"; }
TMP=$(mktemp -d)
LABEL=costhound-smoke=$RUN
# No key and an empty config folder: the free plan, as a new user gets it.
# The quota project is pinned to the same project, whatever the shell has set.
hound() {
  env -u COSTHOUND_LICENSE -u GOOGLE_CLOUD_QUOTA_PROJECT XDG_CONFIG_HOME="$TMP/xdg" \
    "$BIN" gcp -projects "$PROJECT" -quota-project "$PROJECT" "$@"
}

log "costhound's own setup check (read-only), before anything is created"
hound -check || stop "costhound gcp -check is not ready on $PROJECT"

TOUCHED=0 LEAVE=0 FAILED="" VERDICT=""
# What this run could not plant or could not judge yet, one line each: the
# final verdict lists them, so a PASS says what it did and did not prove.
SKIPPED=()
PROVED=.e2e/real-gcp-proved.txt
: > "$PROVED"

# Deletes with retries; "not found" is done. TRIES and PAUSE can be raised for
# the slow kinds (a cluster or a database that is still being created can't be
# deleted yet).
del() {
  local out
  for _ in $(seq 1 "${TRIES:-4}"); do
    if out=$(g "$@" 2>&1); then return 0; fi
    case "$out" in *"was not found"* | *"not found"* | *notFound* | *NOT_FOUND* | *"does not exist"*) return 0 ;; esac
    sleep "${PAUSE:-10}"
  done
  echo "  could not delete (gcloud $*): $out"
  return 1
}

# One kind of resource: lists what this run created (by name prefix, and by
# label where the kind has labels) and deletes it (mode delete) or adds its
# delete command to $left (mode report). A list call that fails proves
# nothing: in report mode it goes to $errs, never read as "clean".
left="" errs=""
kind() {
  local mode=$1 scope=$2 cmd=$3 fmt='value(name)' flt="name~^$RUN-" o name place
  local -a c p
  shift 3
  case "$scope" in
    zone) fmt='value(name,zone.basename())' ;;
    vm | disk)
      fmt='value(name,zone.basename())'
      flt="name~^$RUN- OR labels.$LABEL"
      ;;
    place) fmt='value(name,region.basename())' ;;
    location) fmt='value(name,location)' ;;
  esac
  if ! o=$(g "$@" --filter="$flt" --format="$fmt" 2> "$TMP/err"); then
    [ "$mode" = delete ] || errs+="gcloud $*: $(tail -3 "$TMP/err")"$'\n'
    return 0
  fi
  read -ra c <<< "$cmd"
  while IFS=$'\t' read -r name place; do
    [ -n "$name" ] || continue
    p=()
    case "$scope" in
      zone | disk) p=(--zone "$place") ;;
      vm) p=(--zone "$place" --delete-disks all) ;;
      place) if [ -n "$place" ]; then p=(--region "$place"); else p=(--global); fi ;;
      location) p=(--location "$place") ;;
      global) p=(--global) ;;
      bucket) name=gs://$name ;;
    esac
    if [ "$mode" = delete ]; then
      case "$scope" in
        location | sql) TRIES=40 PAUSE=30 del "${c[@]}" "$name" "${p[@]}" ;;
        *) del "${c[@]}" "$name" "${p[@]}" ;;
      esac
    else
      left+="  CLOUDSDK_CONFIG=$GDIR gcloud ${c[*]} $name ${p[*]} --project $PROJECT"$'\n'
    fi
  done <<< "$o"
  return 0
}

# Every kind this run can have created, in the order they must go: a cluster
# and a group take their VMs with them, a rule goes before its proxy, map and
# backend service, a VM before its address, and a VM delete takes its disks.
sweep() {
  local m=$1
  if [ "$USE_GKE" = 1 ]; then kind "$m" location "container clusters delete" container clusters list; fi
  if [ "$USE_SQL" = 1 ]; then kind "$m" sql "sql instances delete" sql instances list; fi
  if [ "$USE_COMPUTE" = 1 ]; then
    kind "$m" place "compute forwarding-rules delete" compute forwarding-rules list
    kind "$m" global "compute target-http-proxies delete" compute target-http-proxies list
    kind "$m" global "compute url-maps delete" compute url-maps list
    kind "$m" global "compute backend-services delete" compute backend-services list
    kind "$m" global "compute health-checks delete" compute health-checks list
    kind "$m" zone "compute instance-groups managed delete" compute instance-groups managed list
    kind "$m" none "compute instance-templates delete" compute instance-templates list
    kind "$m" vm "compute instances delete" compute instances list
    kind "$m" zone "compute reservations delete" compute reservations list
    kind "$m" none "compute machine-images delete" compute machine-images list
    kind "$m" none "compute images delete" compute images list --no-standard-images
    kind "$m" none "compute snapshots delete" compute snapshots list
    kind "$m" disk "compute disks delete" compute disks list
    kind "$m" place "compute addresses delete" compute addresses list
  fi
  if [ "$USE_GCS" = 1 ]; then kind "$m" bucket "storage rm --recursive" storage buckets list; fi
  return 0
}

cleanup() {
  local code=$?
  set +e
  trap '' INT TERM # a second Ctrl-C must not cut the cleanup short
  if [ "$TOUCHED" = 0 ]; then
    rm -rf "$TMP"
    echo "nothing was created"
    exit "$code"
  fi
  if [ "$LEAVE" = 1 ]; then
    rm -rf "$TMP"
    [ -z "$VERDICT" ] || printf '\n%s\n' "$VERDICT"
    exit "$code"
  fi
  log "cleanup: deleting everything this run created ($RUN)"
  sweep delete
  log "checking nothing from $RUN is left"
  left="" errs=""
  sweep report
  if [ -n "$errs" ]; then
    echo "COULD NOT CHECK what is left (look in the console, filter by name $RUN):"
    echo "$errs"
  fi
  if [ -n "$left" ]; then
    echo "LEFT BEHIND and still billed, delete by hand:"
    printf '%s' "$left"
  elif [ -z "$errs" ]; then
    echo "clean: nothing billable left"
    [ "$MODE" = smoke ] || rm -f "$STATE"
  fi
  echo "Still there, free, on purpose: the APIs (${NEED[*]}$([ ${#TURN_ON[@]} -gt 0 ] && echo "; this run turned on ${TURN_ON[*]}")), the default network with its firewall rules, the default Compute service account."
  echo "To turn an API off again (only if nothing else in the project uses it):"
  echo "  CLOUDSDK_CONFIG=$GDIR gcloud services disable <api> --project $PROJECT"
  if [ -n "$left$errs" ] && [ "$code" = 0 ]; then code=1; fi
  rm -rf "$TMP"
  [ -z "$VERDICT" ] || printf '\n%s\n' "$VERDICT"
  exit "$code"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Runs a command until it works: a freshly enabled API can refuse calls for a
# minute or two.
retry() {
  for _ in $(seq 1 18); do
    if "$@" > /dev/null 2>&1; then return 0; fi
    sleep 10
  done
  "$@" > /dev/null
}

# Waits until the command prints the wanted word; gives up on a failed state
# or after $1 minutes.
wait_for() {
  local mins=$1 want=$2 got=""
  shift 2
  for _ in $(seq 1 $((mins * 3))); do
    got=$("$@" 2> /dev/null || true)
    case "$got" in
      "$want") return 0 ;;
      FAILED | ERROR | SUSPENDED) break ;;
    esac
    sleep 20
  done
  echo "  still '$got' (wanted $want): $*"
  return 1
}

# Scans twice (the text report to read, the JSON to check) and checks every
# expectation written so far. $1 names the report files; the rest are extra
# costhound flags. It is called as `scan ... || FAILED+=...`, which switches
# set -e off inside it, so every step returns its own failure.
scan() {
  local tag=$1
  shift
  if [ ! -s "$EXPECTS" ]; then
    echo "SMOKE FAIL: nothing was planted for $tag, so there is nothing to check"
    return 1
  fi
  log "running costhound (no key): $tag"
  hound -min-usd 0 -ignore-file none "$@" > ".e2e/real-gcp-$tag-report.txt" ||
    { echo "SMOKE FAIL: the scan failed (.e2e/real-gcp-$tag-report.txt)"; return 1; }
  hound -min-usd 0 -ignore-file none "$@" -json > ".e2e/real-gcp-$tag-report.json" 2> ".e2e/real-gcp-$tag-scan.log" ||
    { echo "SMOKE FAIL: the JSON scan failed (.e2e/real-gcp-$tag-scan.log)"; return 1; }
  python3 - "$EXPECTS" "$RUN" ".e2e/real-gcp-$tag-report.json" << 'PY' || return 1
import json, sys
want = [l.strip().split("|") for l in open(sys.argv[1]) if l.strip()]
run = sys.argv[2]
r = json.load(open(sys.argv[3]))

def hit(f, check, name):
    facts = f.get("facts") or {}
    return f["check"] == check and (name in facts.values() or f.get("key", "").endswith("/" + name))

missing, unpriced = [], []
for check, name, mode in want:
    found = [f for f in r["findings"] if hit(f, check, name)]
    if not found:
        missing.append(f"{check}: {name}")
        continue
    f = found[0]
    if f["priced"] and f["monthly_usd"] > 0:
        print(f"  found {check}: {name}  ${f['monthly_usd']:.2f}/month")
    elif mode == "any":
        print(f"  found {check}: {name}  (no price)")
    else:
        unpriced.append(f"{check}: {name}")
extra = [f for f in r["findings"] if run in json.dumps(f) and not any(hit(f, c, n) for c, n, _ in want)]
for f in extra:
    print(f"  also reported (not planted for it) {f['check']}: {f['resource']}")
unread = [s for s in r["meta"]["sources"] if s.get("unjudged")]
if unread:
    print(f"could not read {len(unread)} sources (an API that is off shows up here):")
    for s in unread[:10]:
        print(f"  {s['operation']}: {s.get('error', '')}")
if r.get("incomplete"):
    print("the scan was cut:", r["incomplete"])
if missing or unpriced:
    print("SMOKE FAIL")
    if missing:
        print(" not found:\n  " + "\n  ".join(missing))
    if unpriced:
        print(" found but not priced:\n  " + "\n  ".join(unpriced))
    sys.exit(1)
if not want:
    print("SMOKE FAIL: nothing was expected, so nothing was checked")
    sys.exit(1)
print(f"stage pass (plan {r['plan']}): found all {len(want)} planted resources")
PY
  cat "$EXPECTS" >> "$PROVED"
  echo "full report: .e2e/real-gcp-$tag-report.txt"
}

# No service account, no project SSH keys: nothing can log in to these VMs.
VMFLAGS=(--machine-type e2-micro --image-family debian-12 --image-project debian-cloud
  --boot-disk-type pd-standard --boot-disk-size 10GB --no-service-account --no-scopes
  --metadata block-project-ssh-keys=true)

plant_compute() {
  log "static IPv4 attached to nothing, regional and global"
  g compute addresses create "$RUN-ip" --region "$R"
  expect gcp-unused-public-ip "$RUN-ip"
  g compute addresses create "$RUN-gip" --global --ip-version IPV4
  expect gcp-unused-public-ip "$RUN-gip"

  log "stopped VM that keeps a static IPv4 (e2-micro)"
  g compute addresses create "$RUN-vmip" --region "$R"
  g compute instances create "$RUN-vm" --zone "$Z" "${VMFLAGS[@]}" --address "$RUN-vmip" --labels "$LABEL"
  g compute instances stop "$RUN-vm" --zone "$Z"
  expect gcp-public-ipv4-in-use "$RUN-vm"

  log "managed instance group: one running on-demand e2-micro labelled env=dev, no public IP"
  g compute instance-templates create "$RUN-tpl" "${VMFLAGS[@]}" --no-address --labels "$LABEL,env=dev"
  g compute instance-groups managed create "$RUN-mig" --zone "$Z" --template "$RUN-tpl" --size 1 --base-instance-name "$RUN-mig"
  g compute instance-groups managed wait-until "$RUN-mig" --zone "$Z" --stable --timeout 600
  expect gcp-spot-candidate-nonprod "$RUN-mig"

  # --require-specific-reservation: the group's e2-micro must not use it up.
  log "reservation for one e2-micro nothing uses (skipped if the project may not reserve)"
  if g compute reservations create "$RUN-rsv" --zone "$Z" --vm-count 1 --machine-type e2-micro --require-specific-reservation; then
    expect gcp-unused-reservation "$RUN-rsv"
  else
    echo "reservation not allowed here: skipping the gcp-unused-reservation check"
    SKIPPED+=("gcp-unused-reservation: the project may not create the reservation")
  fi

  # The health check is free; it is there so the backend service is accepted.
  log "classic global HTTP load balancer whose backend service has no backends"
  g compute health-checks create http "$RUN-hc" --global --port 80
  g compute backend-services create "$RUN-bs" --global --load-balancing-scheme EXTERNAL --protocol HTTP --health-checks "$RUN-hc"
  g compute url-maps create "$RUN-um" --global --default-service "$RUN-bs"
  g compute target-http-proxies create "$RUN-px" --global --url-map "$RUN-um"
  g compute forwarding-rules create "$RUN-fr" --global --load-balancing-scheme EXTERNAL --target-http-proxy "$RUN-px" --ports 80
  expect gcp-idle-http-forwarding-rule "$RUN-fr"
}

sql_state() { g sql instances describe "$1" --format='value(state)'; }
plant_sql() {
  retry g sql instances list --limit 1
  # gcloud beta: the plain command can't label an instance when it creates it.
  # No password is set and no network is allowed in: nothing can connect.
  # Backups go with the instance: none may stay behind and be billed.
  local base=(--region "$R" --storage-size 10 --no-storage-auto-increase --no-retain-backups-on-delete --async)
  log "three Cloud SQL instances, created side by side (10 to 25 minutes)"
  g beta sql instances create "$RUN-ha" --database-version POSTGRES_14 --edition enterprise --tier db-custom-1-3840 \
    --availability-type REGIONAL --storage-type SSD --labels "$LABEL,env=dev" "${base[@]}"
  g beta sql instances create "$RUN-off" --database-version POSTGRES_14 --edition enterprise --tier db-f1-micro \
    --storage-type HDD --no-backup --labels "$LABEL" "${base[@]}"
  local old=0
  if g beta sql instances create "$RUN-old" --database-version MYSQL_5_7 --tier db-f1-micro \
    --storage-type HDD --no-backup --labels "$LABEL" "${base[@]}"; then
    old=1
  fi
  wait_for 40 RUNNABLE sql_state "$RUN-ha"
  expect gcp-cloudsql-ha-nonprod "$RUN-ha"
  # PostgreSQL 14 enters extended support on 2027-02-01: a forecast until then.
  expect gcp-cloudsql-extended-support "$RUN-ha" any
  wait_for 20 RUNNABLE sql_state "$RUN-off"
  log "stopping $RUN-off (its disk stays billed)"
  g sql instances patch "$RUN-off" --activation-policy NEVER
  expect gcp-stopped-cloudsql-storage "$RUN-off"
  if [ "$old" = 1 ] && wait_for 20 RUNNABLE sql_state "$RUN-old"; then
    expect gcp-cloudsql-extended-support "$RUN-old"
  else
    echo "MySQL 5.7 can't be created here any more: the priced gcp-cloudsql-extended-support case is skipped"
    SKIPPED+=("gcp-cloudsql-extended-support, priced case: MySQL 5.7 can't be created (the forecast on $RUN-ha still counts)")
  fi
}

gke_status() { g container clusters describe "$1" --location "$2" --format='value(status)'; }
plant_gke() {
  retry g container get-server-config --location "$R" --format='value(defaultClusterVersion)'
  local nodes=(--machine-type e2-medium --disk-type pd-standard --disk-size 20 --async)
  log "two GKE Standard clusters, created side by side (10 to 20 minutes)"
  # A cluster can't be created with 0 nodes: 1 node in one zone, then resized.
  g container clusters create "$RUN-gke-r" --location "$R" --node-locations "$Z" --num-nodes 1 \
    --release-channel extended --labels "$LABEL" "${nodes[@]}"
  g container clusters create "$RUN-gke-z" --location "$Z" --num-nodes 2 --labels "$LABEL,env=dev" "${nodes[@]}"
  wait_for 40 RUNNING gke_status "$RUN-gke-r" "$R"
  wait_for 40 RUNNING gke_status "$RUN-gke-z" "$Z"
  log "resizing $RUN-gke-r to 0 nodes (the regional fee stays)"
  g container clusters resize "$RUN-gke-r" --location "$R" --node-pool default-pool --num-nodes 0
  wait_for 20 RUNNING gke_status "$RUN-gke-r" "$R"
  expect gcp-empty-gke-regional "$RUN-gke-r"
  expect gcp-spot-candidate-nonprod "$RUN-gke-z"
  local ver
  ver=$(g container clusters describe "$RUN-gke-r" --location "$R" --format='value(currentMasterVersion)')
  # Keep in step with gkeExtendedSupportWindows and gkeExtendedSupportUpcomingDays
  # in internal/gcp/check_gke_extsupport_pro.go: the versions that are in
  # extended support today, or whose standard support ends within 180 days
  # (1.34 on 2027-01-25, 1.35 on 2027-04-11; 1.36 joins on 2027-02-10).
  case "$ver" in
    1.32.* | 1.33.* | 1.34.* | 1.35.*) expect gcp-gke-extended-support "$RUN-gke-r" any ;;
    *)
      echo "the Extended channel gave version $ver, more than 180 days from the end of standard support: gcp-gke-extended-support is not expected"
      SKIPPED+=("gcp-gke-extended-support: the Extended channel gave version $ver, outside the check's window")
      ;;
  esac
}

plant_aged() {
  log "unattached disk, stopped VM, and a snapshot, image and machine image of it"
  g compute disks create "$RUN-disk" --zone "$Z" --size 10GB --type pd-standard --labels "$LABEL"
  g compute instances create "$RUN-off" --zone "$Z" "${VMFLAGS[@]}" --no-address --labels "$LABEL"
  g compute instances stop "$RUN-off" --zone "$Z"
  g compute snapshots create "$RUN-snap" --source-disk "$RUN-off" --source-disk-zone "$Z" --storage-location "$R" --labels "$LABEL"
  g compute images create "$RUN-img" --source-disk "$RUN-off" --source-disk-zone "$Z" --storage-location "$R" --labels "$LABEL"
  g compute machine-images create "$RUN-mimg" --source-instance "$RUN-off" --source-instance-zone "$Z" --storage-location "$R"

  log "running e2-micro with a pd-ssd data disk nobody touches"
  g compute disks create "$RUN-ssd" --zone "$Z" --size 10GB --type pd-ssd --labels "$LABEL"
  g compute instances create "$RUN-run" --zone "$Z" "${VMFLAGS[@]}" --no-address \
    --disk "name=$RUN-ssd,device-name=data,auto-delete=yes" --labels "$LABEL,env=dev"

  log "multi-region bucket labelled env=dev with 8 MiB in it"
  g storage buckets create "gs://$RUN-$PROJECT" --location US --default-storage-class STANDARD \
    --uniform-bucket-level-access --public-access-prevention --soft-delete-duration 0
  g storage buckets update "gs://$RUN-$PROJECT" --update-labels "$LABEL,env=dev"
  head -c 8388608 /dev/urandom > "$TMP/blob"
  g storage cp "$TMP/blob" "gs://$RUN-$PROJECT/blob"
}

log "project $PROJECT, account $ACCOUNT, zone $Z, run $RUN"
TOUCHED=1
for a in "${TURN_ON[@]}"; do
  log "turning on $a (it stays on)"
  g services enable "$a"
done
if [ "$USE_COMPUTE" = 1 ]; then
  ZONE_REGION=""
  for _ in $(seq 1 18); do
    ZONE_REGION=$(g compute zones describe "$Z" --format='value(region.basename())' 2> /dev/null) && break
    sleep 10
  done
  [ "$ZONE_REGION" = "$R" ] || { echo "zone $Z is not readable or not in region $R (got '$ZONE_REGION')" >&2; exit 1; }
  # Google creates the default network a little after the API comes on. The
  # VMs and clusters need it: without it the run fails, it is never skipped.
  if [ "$MODE" != check-aged ] && [ "$STAGE" != sql ]; then
    NET=""
    for _ in $(seq 1 18); do
      NET=$(g compute networks describe default --format='value(name)' 2> /dev/null) && break
      sleep 10
    done
    if [ "$NET" != default ]; then
      echo "SMOKE FAIL: project $PROJECT has no \"default\" network after 3 minutes (deleted, or blocked by an organization policy); the VMs and clusters need it. Create one (gcloud compute networks create default --subnet-mode auto) and run again." >&2
      exit 1
    fi
  fi
fi

case "$MODE" in
  smoke)
    for s in "${STAGES[@]}"; do
      log "stage $s"
      : > "$EXPECTS"
      "plant_$s"
      scan "$s" || FAILED+=" $s"
      if [ "$s" != "${STAGES[${#STAGES[@]} - 1]}" ]; then
        log "stage $s done: deleting what it created before the next stage"
        sweep delete
      fi
    done
    ;;
  aged)
    # The state is written first, so a run cut half-way can still be cleaned
    # up with --check-aged. A failed plant is deleted right away by the trap.
    printf 'run=%s\nproject=%s\nregion=%s\nzone=%s\nplanted=%s\n' "$RUN" "$PROJECT" "$R" "$Z" "$(date +%s)" > "$STATE"
    plant_aged
    # The days count from now: everything exists, so nothing is expected early.
    sed -i "s/^planted=.*/planted=$(date +%s)/" "$STATE"
    LEAVE=1
    cat << EOF

LEFT RUNNING on purpose (run $RUN, about \$0.31 a day at list prices):
  VMs      $RUN-run (running), $RUN-off (stopped)
  disks    $RUN-disk, $RUN-ssd, and the two boot disks
  copies   $RUN-snap (snapshot), $RUN-img (image), $RUN-mimg (machine image)
  bucket   gs://$RUN-$PROJECT
Look in (nothing deleted):   COSTHOUND_SMOKE_CONFIRM=$PROJECT $0 $PROJECT --check-aged --keep
Check and delete it all:     COSTHOUND_SMOKE_CONFIRM=$PROJECT $0 $PROJECT --check-aged
Ready from day 1 (snapshot, image, machine image), 4 (bucket), 7 (disks), 16 (pd-ssd disk).
EOF
    ;;
  check-aged)
    [ "$KEEP" = 0 ] || LEAVE=1
    # after <days> <check> <name> [any]: expected only once the run is that old.
    after() {
      if [ "$AGE" -ge "$1" ]; then
        expect "$2" "$3" "${4:-priced}"
      else
        echo "  too early (day $1): $2"
        SKIPPED+=("$2: too early, counts from day $1 (today is day $AGE)")
      fi
    }
    log "the aged run is $AGE whole days old"
    after 1 gcp-old-snapshot "$RUN-snap"
    after 1 gcp-old-custom-image "$RUN-img"
    after 1 gcp-old-machine-image "$RUN-mimg"
    after 4 gcp-multiregion-bucket-nonprod "$RUN-$PROJECT" any
    after 7 gcp-unattached-disk "$RUN-disk"
    after 7 gcp-retained-disk "$RUN-off" any # this check never carries a price
    after 16 gcp-idle-ssd-to-balanced "$RUN-ssd"
    if [ ! -s "$EXPECTS" ]; then
      # Nothing to check means nothing to learn from deleting: it all stays.
      LEAVE=1
      echo "nothing old enough yet (day $AGE; the first checks count from day 1): nothing was scanned, nothing was deleted"
      exit 0
    fi
    scan aged -snapshot-age 1 || FAILED+=" aged"
    ;;
esac

# The verdict: what was proven, and what this run did not get to prove. It is
# printed here and once more as the very last line, after the cleanup.
if [ "$MODE" != aged ]; then
  CHECKS=$(cut -d'|' -f1 "$PROVED" | sort -u | tr '\n' ' ')
  if [ -n "$FAILED" ]; then
    VERDICT="SMOKE FAIL in:$FAILED"
  else
    VERDICT="SMOKE PASS: $(wc -l < "$PROVED" | tr -d ' ') planted resources found, $(wc -w <<< "$CHECKS" | tr -d ' ') checks proven: ${CHECKS% }"
  fi
  if [ ${#SKIPPED[@]} -gt 0 ]; then
    VERDICT+=$'\n'"NOT proven in this run (${#SKIPPED[@]}):"
    for s in "${SKIPPED[@]}"; do VERDICT+=$'\n'"  $s"; done
  fi
  printf '\n%s\n' "$VERDICT"
  [ -z "$FAILED" ] || exit 1
fi
