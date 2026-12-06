# Fix bundles (Pro and Team)

```
costhound plan -out fixes                        # from the newest saved run, or -from report.json
cd fixes/123456789012
./apply-all.sh --check                           # read-only: what is still waste right now
./ch_8f3a1c90d2-unattached-ebs/apply.sh          # one fix
./ch_8f3a1c90d2-unattached-ebs/rollback.sh       # undo it
```

`costhound plan` turns the findings into a folder you can read, commit, review in a pull request and run. It calls no AWS API and runs none of the scripts; `costhound apply` runs the ones you pick, after asking twice. Each fix gets:

- `apply.sh`: refuses credentials for any other AWS account; checks the resource again (and its CloudWatch usage, for usage-based findings) and changes nothing if it is no longer waste; backs up first where AWS allows it (a snapshot, an AMI, the saved settings); checks once more right before the change, since a backup can take hours; prints and logs each change; verifies the result. It stops and asks for a person when something says "careful": termination protection, deletion protection, a Kubernetes volume, a load balancer with redirect or fixed-response rules or a Route 53 record pointing at it, an Auto Scaling group, a replicated secret, a bucket policy that names the endpoint being replaced.
- `rollback.sh`: undoes it from what apply.sh saved. Reversible fixes go back the way they were (a disk type, detailed monitoring, a capacity mode, a scheduled secret deletion, a paused Redshift cluster); restorable ones are rebuilt from their backup (a disk from its snapshot, an instance from its AMI, a load balancer with its listeners and rules, a NAT gateway with its saved IP addresses, a SageMaker endpoint from its config with its instance counts, a Dedicated Host like the old one), usually with a new ID; one-way ones (deleted snapshots, a released IP address, expired logs and images) say so before you run them.

Before deleting a NAT gateway, migrate its routes and pause any automation that could route traffic back to it during apply. Both apply and rollback leave route tables alone.

Before deleting an idle interface endpoint, drain clients and prevent new traffic. Set `ALLOW_IDLE_ENDPOINT` to that endpoint's ID. Before swapping an S3 or DynamoDB interface endpoint, verify that clients can use the gateway endpoint, including IAM policies that depend on the old ID, then set `ALLOW_ENDPOINT_SWAP` to the interface endpoint's ID. For either fix, add `subnet-configurations.json` beside `apply.sh` with the original subnet and fixed IP settings, for example `[{"SubnetId":"subnet-0123456789abcdef0","Ipv4":"10.0.1.40"}]`. Use `Ipv6` for IPv6 addresses. Write `[]` after verifying there are no fixed IPs to restore.

The bundle's README lists the fixes easiest-to-undo first, with the saving, the confidence and what to read before running each one, and every finding that got no script and why (an instance type change, an engine upgrade or a purchase needs a person to decide). Each account folder has an `iam-policy.json` with the actions its scripts call and the ones AWS needs for them (KMS only through EC2 or SageMaker, for backups and endpoints that use your own key), an `apply-all.sh`, and a `run.log` of every change and who made it. It needs bash (macOS's 3.2 works), the AWS CLI v2, and jq for the few fixes that say so.

| Flag | Default | Meaning |
|---|---|---|
| `-out` | | a new or empty folder to write to; an existing bundle is never written over (it keeps its scripts' backup state) |
| `-from` | newest saved run | a JSON report (`costhound -json > report.json`) |
| `-account` | | with saved runs of several accounts: which one |
| `-history-dir` | `costhound/runs` in your config folder | where to find saved runs |
| `-license` | | Pro or Team key, or a file holding it |
| `-only` | all | only these finding IDs |
| `-checks` | all | only these checks |
| `-min-confidence` | low | leave out findings below this confidence |
| `-min-usd` | 0 | leave out priced findings under this many dollars a month |

`costhound apply` reads the same bundle (`plan.json` and each fix's `apply.sh`). It runs every `apply.sh --check` (or only the IDs you pick with `-fix`), prints each fix still worth doing in plain words (what it does, the backup step, undo or **CAN'T BE UNDONE**, saving and confidence), and one line each for fixes that no longer apply. With `-check` it stops there. Otherwise it asks which numbered fixes to run, shows them again with the total saving, asks you to type `yes`, then runs each chosen `apply.sh` with `COSTHOUND_CONFIRM=yes` so the script's own prompt is skipped. costhound still calls no cloud API; the scripts use your CLI login. Exit `0` unless a fix stops with an error (`1`).

| Flag | Default | Meaning |
|---|---|---|
| `-from` | `fixes` | fix bundle folder from `costhound plan -out` |
| `-fix` | all | only these finding IDs (comma-separated); still asks before running |
| `-check` | off | read-only: list fixes after `apply.sh --check`; changes nothing |

See also the fix bundle instructions for [Azure](azure.md#6-fix-bundles) and [Google Cloud](gcp.md#6-fix-bundles).
