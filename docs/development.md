# Development

```
make test     # unit tests of the free and the official build
make e2e      # runs the real binary against moto (a local AWS emulator), seeded with known waste; never touches real AWS
make e2e-fast # the same parts in parallel groups, or only those for a change (dev/e2e-fast.md); not a replacement for make e2e
make release  # official binaries for linux/darwin/windows, a .gz of each + SHA256SUMS in dist/
```

Real-AWS smoke test, on an account you own. It plants small tagged waste, scans it, checks every planted resource was found, then deletes it all (also when a step fails or on Ctrl-C) and asks AWS to prove nothing billable is left. It refuses to start if the profile's account isn't the account ID you pass, and without `--yes` it only prints the plan and its cost. Stages: `core` (the default, about 20 minutes and a few cents), `network`, `compute`, `data`, `rds`, `eks`, `search`, or `all` (56 checks, about 105 minutes, about $1.55). Default region eu-north-1 (`SMOKE_REGION`). Which check each stage proves, and why the rest can't be proven on a real account: [aws-real-coverage.md](aws-real-coverage.md). The AWS session has to outlast the run and its cleanup: an `aws login` session lasts at most 12 hours and the script can't read when it ends, so the plan prints the start time and how long the run may take; log in fresh before a long run. If the session expires anyway, the run stops at once with exit 3, writes what is left to `.e2e/real-left-<run>.txt` and prints two lines to paste: `aws login --profile <p>`, then `scripts/real-aws-smoke.sh <p> <account> --cleanup <run> --yes`, which replays `.e2e/real-undo-<run>.txt` in the normal cleanup's order (what is already gone counts as done) and runs the same proof. The same command finishes a run that was killed outright. Without `--yes` it prints every command it would run, in order. The undo file is code (the cleanup runs its commands), so `--cleanup` first checks every line and refuses the file (exit 2, naming the line) when one isn't a command the script writes there; it also refuses a file from another account, and warns when a file names no account.

`--aged --yes` plants six aged checks. Read on day 1 with `--keep-later` to verify and delete the four billable resources (about $1.85 for the first day, subject to live pricing). Read again on days 30 and 91. Day 91 finishes cleanup. Failures keep the plant and save reports beside its record. The script copies the plant record and undo file to `SMOKE_RECORD_DIR` (default `~/.local/share/costhound-smoke`), where both `--check-aged` and `--cleanup` can find them by run ID. Use `--cleanup <run> --yes` to delete an aged plant at any time. See [Aged run](aws-real-coverage.md#aged-run).

```
make build && scripts/real-aws-smoke.sh <profile> <account-id> --stage all --yes
make build && scripts/real-aws-smoke.sh <profile> <account-id> --aged --yes
scripts/real-aws-smoke.sh <profile> <account-id> --check-aged <run> --keep-later --yes
```

Real-GCP smoke test, on a project you own. It creates small labelled waste (a few cents to under 50 cents, by stage), scans it, checks every planted resource was found, then deletes it all, even if a step fails. It uses only the gcloud login in `~/.config/gcloud-costhound` and refuses to start with any other, and it only prints the plan and the cost until `COSTHOUND_SMOKE_CONFIRM` names the project:

```
make build && COSTHOUND_SMOKE_CONFIRM=<project-id> scripts/real-gcp-smoke.sh <project-id> --stage compute   # or sql, gke, all
```

`--aged` plants what only counts after days and leaves it running (about $0.31 a day); `--check-aged` scans it later and deletes it. Which of the 86 GCP checks a real project can prove, and why the rest can't: [gcp-real-coverage.md](gcp-real-coverage.md).

How a scan scales with the size of the account (API calls, CloudWatch metrics, memory), measured on moto with `scripts/scale-moto.sh`: [dev/scale.md](dev/scale.md).
