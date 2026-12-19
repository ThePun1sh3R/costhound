#!/usr/bin/env bash
# Faster e2e: run the sourced parts of scripts/e2e-moto.sh in parallel groups
# ("shards"), each group on its own port with its own moto, or run only the
# parts that exercise the checks or files you changed.
#
# It changes nothing in e2e-moto.sh: every group is one
#   E2E_ONLY="<parts>" E2E_PORT=<port> scripts/e2e-moto.sh
# so it covers exactly what E2E_ONLY covers: the sourced parts
# (scripts/e2e-<part>.sh). The inline base parts of e2e-moto.sh (free checks,
# team, ledger, organization, ...) need the base seed and are NOT run here.
# `make e2e` stays the gate before a release. More: docs/dev/e2e-fast.md.
#
# Usage:
#   scripts/e2e-shard.sh [options] [part ...]
#     part ...          run only these parts (pro29c pro30a ...); default: all
#     -n, --shards N    parallel groups (default 3, at most 8)       [SHARDS]
#     --checks "a,b"    only the parts that mention these check IDs  [E2E_CHECKS]
#     --files "f g"     only the parts for these changed files       [E2E_CHANGED]
#     --since REF       like --files, for everything changed since the git
#                       ref REF (committed or not, untracked too)    [E2E_SINCE]
#     --list            print the plan (parts, groups, ports) and stop
#
# Environment:
#   E2E_SHARD_PORT   base port; group i listens on base+i (default 5460)
#   E2E_SHARD_MEM    memory cap of ONE group (default 6G); N groups can use N times this
#   E2E_SHARD_CPU    CPU cap of one group (default 400%)
#   E2E_SHARD_SCOPE  0 = don't wrap groups in a systemd scope (default: wrap when systemd-run works)
#   E2E_SHARD_KEEP_GOING  0 = a group stops at its first failed part (default 1:
#                    the group starts again on a fresh moto with the parts after it)
#   E2E_SHARD_SKIP   parts to leave out, space separated
#
# Exit: 0 every selected part passed (or the change maps to no part);
#       1 a part failed or did not run; 2 bad usage or nothing selectable.
set -uo pipefail
cd "$(dirname "$0")/.."

SCRIPT=${E2E_SHARD_SCRIPT:-scripts/e2e-moto.sh}
BIN=bin/costhound
TIMES=.e2e/e2e-shard-times.txt
WEIGHTS=scripts/e2e-shard-weights.txt
HUB=${E2E_SUBSET_HUB:-12}

die() { echo "e2e-shard: $*" >&2; exit 2; }

# ---------------------------------------------------------------- worker ----
# One group: run its parts through e2e-moto.sh, restart after a failed part.
# Called by the parent as: e2e-shard.sh --worker <i> <port> <rundir> <part>...
worker() {
  local i=$1 port=$2 run=$3; shift 3
  local -a remaining=("$@") wrap=()
  local log=$run/shard-$i.log res=$run/shard-$i.result attempt=0
  echo "$BASHPID" > "$run/shard-$i.pid"
  : > "$log"; : > "$res"
  if [ "${E2E_SHARD_SCOPE_ON:-0}" = 1 ]; then
    wrap=(systemd-run --user --scope --quiet -p "MemoryMax=${E2E_SHARD_MEM:-6G}" -p MemorySwapMax=512M
      -p "CPUQuota=${E2E_SHARD_CPU:-400%}" nice -n 15)
  fi
  while [ ${#remaining[@]} -gt 0 ]; do
    attempt=$((attempt + 1))
    local stamps=$run/shard-$i.stamps.$attempt start k rc j prev t
    : > "$stamps"
    start=$(date +%s)
    echo "[shard $i] start: ${remaining[*]} (port $port)"
    echo "=== attempt $attempt: E2E_ONLY=\"${remaining[*]}\" E2E_PORT=$port $SCRIPT" >> "$log"
    "${wrap[@]}" env GOMAXPROCS="${GOMAXPROCS:-4}" GOFLAGS="${GOFLAGS:--p=4}" \
      E2E_ONLY="${remaining[*]}" E2E_PORT="$port" "$SCRIPT" 2>&1 | while IFS= read -r line; do
      printf '%s\n' "$line" >> "$log"
      case $line in
        "E2E PASS"*) date +%s >> "$stamps"; echo "[shard $i] $line" ;;
        "E2E FAIL"*) echo "[shard $i] $line" ;;
      esac
    done
    rc=${PIPESTATUS[0]}
    # Every part prints exactly one "E2E PASS" line, in order: the k-th line
    # is the k-th part of this attempt.
    k=$(wc -l < "$stamps")
    [ "$k" -gt ${#remaining[@]} ] && k=${#remaining[@]}
    prev=$start; j=0
    while IFS= read -r t; do
      [ "$j" -lt "$k" ] || break
      printf '%s\tPASS\t%s\n' "${remaining[$j]}" "$((t - prev))" >> "$res"
      prev=$t; j=$((j + 1))
    done < "$stamps"
    if [ "$k" -ge ${#remaining[@]} ]; then
      if [ "$rc" -ne 0 ]; then # all parts passed, then the script failed on its way out
        printf '%s\tFAIL\t0\n' "(exit $rc after the last part)" >> "$res"
        echo "[shard $i] exit $rc after its last part: see $log"
      fi
      break
    fi
    # remaining[k] did not pass: it failed (rc != 0) or printed no PASS line.
    printf '%s\tFAIL\t%s\n' "${remaining[$k]}" "$(($(date +%s) - prev))" >> "$res"
    echo "[shard $i] FAIL: ${remaining[$k]} (exit $rc); last lines of $log:"
    tail -n 15 "$log" | sed "s/^/[shard $i]   | /"
    remaining=("${remaining[@]:$((k + 1))}")
    if [ "${E2E_SHARD_KEEP_GOING:-1}" != 1 ] || [ "$rc" -eq 0 ]; then
      for t in "${remaining[@]}"; do printf '%s\tNOTRUN\t0\n' "$t" >> "$res"; done
      break
    fi
  done
  echo "[shard $i] done"
}

if [ "${1:-}" = --worker ]; then shift; worker "$@"; exit 0; fi

# ------------------------------------------------------------- arguments ----
SHARDS=${SHARDS:-3}
CHECKS=${E2E_CHECKS:-}
CHANGED=${E2E_CHANGED:-}
SINCE=${E2E_SINCE:-}
LIST=0
EXPLICIT=()
while [ $# -gt 0 ]; do
  case $1 in
    -n|--shards) [ $# -ge 2 ] || die "$1 needs a number"; SHARDS=$2; shift 2 ;;
    --checks) [ $# -ge 2 ] || die "--checks needs check IDs"; CHECKS=$2; shift 2 ;;
    --files) [ $# -ge 2 ] || die "--files needs file paths"; CHANGED=$2; shift 2 ;;
    --since) [ $# -ge 2 ] || die "--since needs a git ref"; SINCE=$2; shift 2 ;;
    --list) LIST=1; shift ;;
    -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option $1 (see --help)" ;;
    *) EXPLICIT+=("$1"); shift ;;
  esac
done
case $SHARDS in ''|*[!0-9]*) die "shards must be a number, got '$SHARDS'" ;; esac
{ [ "$SHARDS" -ge 1 ] && [ "$SHARDS" -le 8 ]; } || die "shards must be 1 to 8, got $SHARDS"

# The parts, in the order e2e-moto.sh sources them (that list is the truth:
# a scripts/e2e-*.sh it doesn't source is not a part).
mapfile -t ALL < <(sed -n 's/^[[:space:]]*\. scripts\/e2e-\([A-Za-z0-9_]*\)\.sh[[:space:]]*$/\1/p' "$SCRIPT" | awk '!seen[$0]++')
[ ${#ALL[@]} -gt 0 ] || die "found no sourced parts in $SCRIPT"
is_part() { local p; for p in "${ALL[@]}"; do [ "$p" = "$1" ] && return 0; done; return 1; }

# ------------------------------------------------- changed-subset mapping ----
# A check ID maps to every part whose script mentions it as a whole word.
# A changed Go file maps through the check IDs it names (string literals that
# are real AWS check IDs, from `costhound checks`). What can't be narrowed
# (shared code, a registry file naming more than $HUB checks) selects every
# part; GCP/Azure code, tests and docs select none (moto is AWS only).
SELECT_ALL=0
SELECTED=()
NOTES=()
add_part() { local p; for p in "${SELECTED[@]:-}"; do [ "$p" = "$1" ] && return; done; SELECTED+=("$1"); }
parts_for_check() { # prints the parts that mention check ID $1
  local p
  for p in "${ALL[@]}"; do
    grep -Eq -- "(^|[^A-Za-z0-9-])$1(\$|[^A-Za-z0-9-])" "scripts/e2e-$p.sh" 2>/dev/null && echo "$p"
  done
  return 0
}
in_base() { # is check ID $1 asserted by the inline base parts?
  sed '/^[[:space:]]*\. scripts\/e2e-/d' "$SCRIPT" | grep -Eq -- "(^|[^A-Za-z0-9-])$1(\$|[^A-Za-z0-9-])"
}
KNOWN=
known_ids() {
  [ -n "$KNOWN" ] && return
  [ -x "$BIN" ] || die "mapping files to checks needs $BIN: make build"
  KNOWN=$("$BIN" checks -cloud aws -json | sed -n 's/^ *"id": "\([a-z0-9-]*\)",\{0,1\}$/\1/p' | sort -u)
  [ -n "$KNOWN" ] || die "'$BIN checks -cloud aws -json' listed no check IDs"
}
map_check() { # $1 = check ID, $2 = why (for the notes)
  local id=$1 found also
  found=$(parts_for_check "$id")
  if [ -n "$found" ]; then
    for p in $found; do add_part "$p"; done
    in_base "$id" && also=", and the base parts (make e2e)" || also=""
    NOTES+=("$id -> $(echo $found)$also${2:+ ($2)}")
  elif in_base "$id"; then
    NOTES+=("$id -> only the base parts of e2e-moto.sh assert it: not selectable, needs the full make e2e${2:+ ($2)}")
    BASE_ONLY=1
  else
    NOTES+=("$id -> no e2e part mentions it${2:+ ($2)}")
    UNKNOWN=1
  fi
}
map_file() {
  local f=${1#./} ids n id
  case $f in
    scripts/e2e-moto.sh) SELECT_ALL=1; NOTES+=("$f -> every part (the runner itself)"); return ;;
    scripts/e2e-*.sh)
      id=${f#scripts/e2e-}; id=${id%.sh}
      if is_part "$id"; then add_part "$id"; NOTES+=("$f -> $id"); else NOTES+=("$f -> not a part"); fi
      return ;;
    *_test.go|internal/gcp/*|internal/azure/*) NOTES+=("$f -> no part (unit tests cover it; moto e2e is AWS only)"); return ;;
    *.go) ;;
    go.mod|go.sum) SELECT_ALL=1; NOTES+=("$f -> every part (dependencies)"); return ;;
    *) NOTES+=("$f -> no part (not code the e2e runs)"); return ;;
  esac
  if [ ! -f "$f" ]; then SELECT_ALL=1; NOTES+=("$f -> every part (deleted or missing Go file)"); return; fi
  known_ids
  ids=$(grep -o '"[a-z0-9][a-z0-9-]*"' "$f" | tr -d '"' | sort -u | comm -12 - <(echo "$KNOWN"))
  n=$(echo "$ids" | grep -c . || true)
  if [ "$n" -eq 0 ]; then SELECT_ALL=1; NOTES+=("$f -> every part (shared code: names no check ID)"); return; fi
  if [ "$n" -gt "$HUB" ]; then SELECT_ALL=1; NOTES+=("$f -> every part (names $n check IDs, over $HUB)"); return; fi
  for id in $ids; do map_check "$id" "$f"; done
}

BASE_ONLY=0 UNKNOWN=0 SUBSET=0
if [ -n "$SINCE" ]; then
  git rev-parse --verify --quiet "$SINCE^{commit}" > /dev/null || die "--since: '$SINCE' is not a git commit"
  CHANGED="$CHANGED $(git diff --name-only "$SINCE" --; git ls-files --others --exclude-standard)"
  SUBSET=1
fi
if [ -n "${CHECKS// /}" ]; then
  SUBSET=1
  for id in ${CHECKS//,/ }; do map_check "$id" ""; done
fi
if [ -n "${CHANGED// /}" ]; then
  SUBSET=1
  for f in $CHANGED; do map_file "$f"; done
fi
for p in "${EXPLICIT[@]:-}"; do
  [ -n "$p" ] || continue
  # An explicit name only needs its script (so a part not yet wired into
  # e2e-moto.sh can be tried alone).
  [ -f "scripts/e2e-$p.sh" ] || die "no scripts/e2e-$p.sh (parts: ${ALL[*]})"
  add_part "$p"
done

if [ "$SUBSET" = 1 ]; then
  echo "e2e-shard: changed-subset mapping"
  for n in "${NOTES[@]:-}"; do [ -n "$n" ] && echo "  $n"; done
fi
if [ "$SELECT_ALL" = 1 ] || { [ "$SUBSET" = 0 ] && [ ${#EXPLICIT[@]} -eq 0 ]; }; then
  PARTS=("${ALL[@]}")
else
  # Keep e2e-moto.sh's order; explicit names it doesn't source go last.
  PARTS=()
  for p in "${ALL[@]}"; do for s in "${SELECTED[@]:-}"; do [ "$p" = "$s" ] && PARTS+=("$p"); done; done
  for s in "${SELECTED[@]:-}"; do [ -n "$s" ] && ! is_part "$s" && PARTS+=("$s"); done
fi
if [ -n "${E2E_SHARD_SKIP:-}" ]; then
  KEPT=()
  for p in "${PARTS[@]:-}"; do case " $E2E_SHARD_SKIP " in *" $p "*) ;; *) [ -n "$p" ] && KEPT+=("$p") ;; esac; done
  PARTS=("${KEPT[@]:-}")
fi
[ -n "${PARTS[0]:-}" ] || PARTS=()

if [ ${#PARTS[@]} -eq 0 ]; then
  [ "$UNKNOWN" = 1 ] && die "nothing to run: no e2e part mentions the check(s) above (a typo?)"
  [ "$BASE_ONLY" = 1 ] && die "nothing to run here: only the base parts assert the check(s) above, run make e2e"
  echo "e2e-shard: the change maps to no e2e part, nothing to run"
  exit 0
fi

# ------------------------------------------------------------- the plan ----
# Balance the groups by how long each part took: the last sharded run here
# ($TIMES), else the shipped table ($WEIGHTS), else the script's line count.
weight() {
  local w=
  [ -f "$TIMES" ] && w=$(awk -v p="$1" '$1 == p { v = $2 } END { print v }' "$TIMES")
  [ -z "$w" ] && [ -f "$WEIGHTS" ] && w=$(awk -v p="$1" '$1 == p { v = $2 } END { print v }' "$WEIGHTS")
  [ -z "$w" ] && w=$(wc -l < "scripts/e2e-$1.sh")
  [ "$w" -ge 1 ] 2>/dev/null || w=1
  echo "$w"
}
[ "$SHARDS" -gt ${#PARTS[@]} ] && SHARDS=${#PARTS[@]}
declare -a GROUP LOAD
for ((i = 1; i <= SHARDS; i++)); do GROUP[i]=""; LOAD[i]=0; done
declare -A W GOF
TOTALW=0
for p in "${PARTS[@]}"; do W[$p]=$(weight "$p"); TOTALW=$((TOTALW + W[$p])); done
# Longest first, each into the lightest group so far.
while read -r w p; do
  best=1
  for ((i = 2; i <= SHARDS; i++)); do [ "${LOAD[i]}" -lt "${LOAD[best]}" ] && best=$i; done
  GOF[$p]=$best; LOAD[best]=$((LOAD[best] + w))
done < <(for p in "${PARTS[@]}"; do echo "${W[$p]} $p"; done | sort -k1,1nr -s)
for p in "${PARTS[@]}"; do i=${GOF[$p]}; GROUP[i]="${GROUP[i]:+${GROUP[i]} }$p"; done # original order inside a group

BASEPORT=${E2E_SHARD_PORT:-5460}
case $BASEPORT in ''|*[!0-9]*) die "E2E_SHARD_PORT must be a number" ;; esac
MEM=${E2E_SHARD_MEM:-6G}
fmt() { printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); }
LONGEST=0
echo "e2e-shard: ${#PARTS[@]} of ${#ALL[@]} parts in $SHARDS group(s)"
for ((i = 1; i <= SHARDS; i++)); do
  echo "  shard $i, port $((BASEPORT + i)), about $(fmt "${LOAD[i]}"): ${GROUP[i]}"
  [ "${LOAD[i]}" -gt "$LONGEST" ] && LONGEST=${LOAD[i]}
done
echo "  estimate: about $(fmt "$LONGEST") in parallel, $(fmt "$TOTALW") one after the other"
echo "  not run here: the inline base parts of $SCRIPT (make e2e runs them)"
[ "$LIST" = 1 ] && exit 0

# ------------------------------------------------------------ preflight ----
[ -x "$BIN" ] || die "build first: make build"
SIGNKEY=${COSTHOUND_SIGNING_KEY:-$HOME/.config/costhound-seller/signing.key}
[ -f "$SIGNKEY" ] || die "the parts are paid scans and need the seller's signing key ($SIGNKEY)"
for ((i = 1; i <= SHARDS; i++)); do
  if (exec 3<> "/dev/tcp/127.0.0.1/$((BASEPORT + i))") 2>/dev/null; then
    die "port $((BASEPORT + i)) is in use: set E2E_SHARD_PORT to a free range"
  fi
done
# Everything the groups share is made here, once, before they start: N groups
# creating one venv or writing one binary at the same moment would race
# (go build writes its output in place, also when nothing changed, and a
# binary being written can't be run). The groups then get a `go` in front of
# their PATH that skips exactly these two builds (see the shim below).
if [ ! -x .e2e/venv/bin/moto_server ]; then
  PIN=$(grep -o 'moto\[server\]==[0-9.]*' "$SCRIPT" | head -n 1)
  [ -n "$PIN" ] || die "can't read the moto version from $SCRIPT"
  echo "e2e-shard: installing $PIN into .e2e/venv (once)"
  mkdir -p .e2e && python3 -m venv .e2e/venv && .e2e/venv/bin/pip install -q "$PIN" || die "can't set up .e2e/venv"
fi
go build -o bin/costhound-oss . || die "can't build the open-source binary"
go build -tags pro -o bin/costhound-license ./cmd/costhound-license || die "can't build the license tool"

SCOPE_ON=0
if [ "${E2E_SHARD_SCOPE:-auto}" != 0 ] && command -v systemd-run > /dev/null &&
  systemd-run --user --scope --quiet true 2>/dev/null; then
  SCOPE_ON=1
fi
if [ "$SCOPE_ON" = 1 ]; then
  echo "e2e-shard: each group capped at MemoryMax=$MEM, CPUQuota=${E2E_SHARD_CPU:-400%} (up to $SHARDS x $MEM in total)"
else
  echo "e2e-shard: WARNING: no systemd scope, the groups run uncapped; wrap this command yourself (docs/dev/e2e-fast.md)"
fi

# ------------------------------------------------------------------ run ----
mkdir -p .e2e
RUN=$(mktemp -d .e2e/shard-run.XXXXXX)
REAL_GO=$(command -v go)
mkdir "$RUN/shim"
cat > "$RUN/shim/go" <<SHIM
#!/usr/bin/env bash
# Written by scripts/e2e-shard.sh: the two binaries e2e-moto.sh builds were
# built once before the groups started; building them again from every group
# would write them while another group runs them. Anything else is the real go.
if [ "\${1:-}" = build ]; then
  case " \$* " in *" -o bin/costhound-oss "*|*" -o bin/costhound-license "*) exit 0 ;; esac
fi
exec "$REAL_GO" "\$@"
SHIM
chmod +x "$RUN/shim/go"
SHIMDIR=$(cd "$RUN/shim" && pwd)
T0=$(date +%s)
PIDS=()
stop_all() {
  trap - INT TERM
  echo "e2e-shard: stopping the groups..." >&2
  for f in "$RUN"/shard-*.pid; do
    [ -f "$f" ] && kill -TERM -- "-$(cat "$f")" 2>/dev/null
  done
  wait 2>/dev/null
  exit 130
}
trap stop_all INT TERM
for ((i = 1; i <= SHARDS; i++)); do
  # A session of its own per group, so one signal reaches its moto and scans.
  # shellcheck disable=SC2086
  PATH="$SHIMDIR:$PATH" E2E_SHARD_SCOPE_ON=$SCOPE_ON setsid --wait "$0" --worker "$i" "$((BASEPORT + i))" "$RUN" ${GROUP[i]} &
  PIDS+=($!)
done
wait "${PIDS[@]}"
trap - INT TERM
WALL=$(($(date +%s) - T0))

# ------------------------------------------------------------ aggregate ----
PASS=0 FAIL=0 NOTRUN=0 SERIAL=0
FAILED=()
echo
echo "== e2e-shard summary (logs: $RUN) =="
for ((i = 1; i <= SHARDS; i++)); do
  res=$RUN/shard-$i.result
  gp=0 gn=0 line="" extra=""
  for p in ${GROUP[i]}; do
    st=$([ -f "$res" ] && awk -F'\t' -v p="$p" '$1 == p { print $2 "\t" $3; exit }' "$res")
    case ${st%%$'\t'*} in
      PASS)
        PASS=$((PASS + 1)); gp=$((gp + 1)); SERIAL=$((SERIAL + ${st##*$'\t'}))
        line="$line $p(${st##*$'\t'}s)" ;;
      FAIL) FAIL=$((FAIL + 1)); FAILED+=("$p:$i"); line="$line $p(FAIL)" ;;
      *) NOTRUN=$((NOTRUN + 1)); FAILED+=("$p:$i"); line="$line $p(not run)" ;;
    esac
    gn=$((gn + 1))
  done
  if [ -f "$res" ] && grep -q '^(exit ' "$res"; then extra="; $(awk -F'\t' '/^\(exit /{print $1}' "$res")"; FAIL=$((FAIL + 1)); FAILED+=("(shard $i exit):$i"); fi
  echo "shard $i (port $((BASEPORT + i))): $gp/$gn PASS:$line$extra"
done
# Remember how long each part took, to balance the next run.
if [ "$PASS" -gt 0 ]; then
  { [ -f "$TIMES" ] && cat "$TIMES"; cat "$RUN"/shard-*.result | awk -F'\t' '$2 == "PASS" { print $1, $3 }'; } |
    awk '{ t[$1] = $2 } END { for (p in t) print p, t[p] }' | sort > "$TIMES.new" && mv "$TIMES.new" "$TIMES"
fi
TOTAL=${#PARTS[@]}
for f in "${FAILED[@]:-}"; do
  [ -n "$f" ] || continue
  p=${f%%:*}; i=${f##*:}
  case $p in
    "("*) echo "FAILED: shard $i ended with an error after its parts: $RUN/shard-$i.log" ;;
    *) echo "FAILED: $p (shard $i): $RUN/shard-$i.log; alone: E2E_ONLY=$p E2E_PORT=$((BASEPORT + i)) $SCRIPT" ;;
  esac
done
echo "wall $(fmt "$WALL"); the passed parts took $(fmt "$SERIAL") added up"
if [ "$FAIL" -eq 0 ] && [ "$NOTRUN" -eq 0 ] && [ "$PASS" -eq "$TOTAL" ]; then
  echo "E2E SHARD PASS: $PASS/$TOTAL parts PASS in $SHARDS group(s) (base parts of $SCRIPT not included: make e2e)"
  exit 0
fi
echo "E2E SHARD FAIL: $PASS/$TOTAL parts PASS, $FAIL failed, $NOTRUN not run"
exit 1
