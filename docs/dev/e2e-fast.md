# The fast e2e (`make e2e-fast`)

`make e2e` runs every part one after the other on one moto and takes about
4.5 hours. `make e2e-fast` (`scripts/e2e-shard.sh`) runs the sourced parts
(`scripts/e2e-<part>.sh`) in parallel groups, each group on its own port with
its own moto, or only the parts that exercise what you changed.

It is a development shortcut. It drives `scripts/e2e-moto.sh` through
`E2E_ONLY`, so it skips the base seed and the inline base parts (free checks,
acknowledge, keyless release, team, ledger, aurora, team automation,
organization). **`make e2e` stays the gate before a release.**

## Use

```
make e2e-fast                                  # every sourced part, 3 groups
make e2e-fast SHARDS=4                         # 4 groups (1 to 8)
make e2e-fast E2E_CHECKS=idle-efs,quiet-accelerator   # only the parts that mention these checks
make e2e-fast E2E_SINCE=main                   # only the parts for what changed since main
make e2e-fast E2E_CHANGED="internal/checks/accelerator_pro.go"
scripts/e2e-shard.sh -n 2 pro29p pro29t        # named parts
scripts/e2e-shard.sh --list --since main       # print the plan, run nothing
```

The last lines are the result: one line per group, a `FAILED:` line per part
that failed or did not run (with its log and the command to run it alone), then

```
E2E SHARD PASS: 33/33 parts PASS in 4 group(s) ...     exit 0
E2E SHARD FAIL: 31/33 parts PASS, 2 failed, 0 not run  exit 1
```

Exit 2 is a usage error or a selection nothing can run. Logs are in
`.e2e/shard-run.<id>/shard-<i>.log`.

A group that hits a failed part starts again on a fresh moto with the parts
after it, so one failure doesn't hide the others (`E2E_SHARD_KEEP_GOING=0`
stops the group instead).

## The changed-subset mapping

- A check ID selects every part whose script mentions it as a whole word
  (a grep of `scripts/e2e-<part>.sh`). An ID only the base parts assert can't
  be selected: the run says so and needs `make e2e`. An ID no part mentions is
  an error (exit 2).
- A changed Go file selects through the check IDs it names: its string
  literals that are real AWS check IDs (`bin/costhound checks -cloud aws`).
- What can't be narrowed selects every part: a Go file that names no check ID
  (shared code), one that names more than 12 (a registry such as
  `internal/checks/owners.go`; `E2E_SUBSET_HUB`), a deleted Go file, `go.mod`,
  `scripts/e2e-moto.sh`.
- `scripts/e2e-<part>.sh` selects that part. Tests, `internal/gcp`,
  `internal/azure`, docs and other non-Go files select nothing (moto is AWS
  only).

The mapping is by name, so it can miss: a check whose ID is a constant defined
in another file is treated as shared code (every part), and a change in shared
code that only one check uses still runs everything.

## Memory and concurrency

Each group is a moto server plus the scans against it. The runner wraps every
group in its own systemd scope: `MemoryMax=6G`, `MemorySwapMax=512M`,
`CPUQuota=400%`, `nice 15`, `GOMAXPROCS=4` (`E2E_SHARD_MEM`, `E2E_SHARD_CPU`).
That is a cap per group, so the whole run can use up to `SHARDS` x 6G and
`SHARDS` x 4 cores: 3 groups fit a 32 GB laptop next to other work, 4 only
when nothing else heavy runs. A group over its cap is killed and its part
reported as failed. Without a working `systemd-run --user` the runner warns
and the groups run uncapped: wrap the command yourself.

Ports: group `i` listens on `E2E_SHARD_PORT + i` (default 5461 and up); the
runner refuses to start when one is taken. Don't start two sharded runs, or a
sharded run and `make e2e`, in the same checkout: they share `bin/` and
`.e2e/`.

## Known limits

- The groups share `.e2e/moto.log` (e2e-moto.sh's fixed path), so it is
  interleaved. To read moto's log for a failed part, run that part alone with
  the command on its `FAILED:` line.
- A part on a fresh moto doesn't see what earlier parts planted. The parts are
  written to plant what they assert on, but only the full run proves them
  together.
- The balance uses measured seconds per part: your last sharded run
  (`.e2e/e2e-shard-times.txt`), else `scripts/e2e-shard-weights.txt`.
- The parts are paid scans: the runner needs the seller's signing key, like
  `E2E_ONLY`.
