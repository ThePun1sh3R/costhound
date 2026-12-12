# Development

```
make test     # unit tests of the free and the official build
make e2e      # runs the real binary against moto (a local AWS emulator), seeded with known waste; never touches real AWS
make release  # official binaries for linux/darwin/windows, a .gz of each + SHA256SUMS in dist/
```

Real-AWS smoke test, on an account you own. It plants small tagged waste, scans it, checks every planted resource was found, then deletes it all (also when a step fails or on Ctrl-C) and asks AWS to prove nothing billable is left. It refuses to start if the profile's account isn't the account ID you pass, and without `--yes` it only prints the plan and its cost. Stages: `core` (the default, about 20 minutes and a few cents), `network`, `compute`, `data`, `rds`, `eks`, `search`, or `all` (56 checks, about 105 minutes, about $1.55). Default region eu-north-1 (`SMOKE_REGION`). Which check each stage proves, and why the rest can't be proven on a real account: [aws-real-coverage.md](aws-real-coverage.md).

```
make build && scripts/real-aws-smoke.sh <profile> <account-id> --stage all --yes
```

Real-GCP smoke test, on a project you own. It creates small labelled waste (a few cents to under 50 cents, by stage), scans it, checks every planted resource was found, then deletes it all, even if a step fails. It uses only the gcloud login in `~/.config/gcloud-costhound` and refuses to start with any other, and it only prints the plan and the cost until `COSTHOUND_SMOKE_CONFIRM` names the project:

```
make build && COSTHOUND_SMOKE_CONFIRM=<project-id> scripts/real-gcp-smoke.sh <project-id> --stage compute   # or sql, gke, all
```

`--aged` plants what only counts after days and leaves it running (about $0.31 a day); `--check-aged` scans it later and deletes it. Which of the 86 GCP checks a real project can prove, and why the rest can't: [gcp-real-coverage.md](gcp-real-coverage.md).

How a scan scales with the size of the account (API calls, CloudWatch metrics, memory), measured on moto with `scripts/scale-moto.sh`: [dev/scale.md](dev/scale.md).
