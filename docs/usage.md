# Usage

## Run

See [install](install.md) and [permissions](permissions.md) for first-time setup. Every enabled region is scanned in parallel. The report lists any regions your account can't use once.

Progress goes to stderr, never into the report: a line per region when it is done, and, every 20 seconds in which no region finished (for example during the S3 bucket reads before the regions and the account-wide reads after them), a "still reading" line with how far the scan got and how many read calls it made. Azure and GCP scans print the same line with the time only.

```
costhound                          # every enabled region, default AWS credentials
costhound -check                   # verify access only (read-only, no findings, no license needed)
costhound -profile my-account      # a named AWS profile
costhound -regions eu-west-1,us-east-1
costhound -json > waste.json       # for scripts and spreadsheets
costhound -no-fix                  # hide the fix commands
costhound buy                      # purchase link with this account's ID already filled in
costhound checks                   # every check, per cloud and plan (no license needed)
```

A scan takes flags only, and a command (`checks`, `buy`, `azure`, ...) goes first. Any other word stops costhound with exit 2 before it reads AWS, so `costhound scan -profile prod` never falls back to your default login. `costhound help` and `costhound version` work like `-help` and `-version`. On/off flags take no value: `-no-fix`, not `-no-fix true`.

Pro and Team:

```
costhound -license <key>                     # or save it as costhound/license in your config folder
costhound -html report.html                  # interactive report: charts, filters, savings calculator, CSV
costhound plan -out fixes                    # fix bundle: scripts to review, with a backup where AWS allows one and a rollback
costhound summary                            # latest saved scan of every AWS, Azure and GCP scope (history only)
costhound savings -month YYYY-MM             # monthly verified-savings report from the ledger
costhound -org                               # Team: every account of your AWS Organization
costhound -slack-webhook https://hooks.slack.com/...   # Team: post a summary
costhound -fail-over 500                     # Team: exit 3 when waste is >= $500/mo (for CI)
costhound serve                              # Team: local dashboard on http://127.0.0.1:8090 over your saved runs
```

<details>
<summary><b>Show every flag</b></summary>

| Flag | Default | Meaning |
|---|---|---|
| `-profile` | | AWS profile to use |
| `-regions` | all enabled | comma-separated regions. A name AWS doesn't know stops the run before anything is scanned (exit 2). A region the account hasn't enabled is skipped and listed under "Couldn't check" (with `-org`, per account) |
| `-check` | off | verify AWS access only (read-only; no findings); with `-regions`, a name AWS doesn't list for this login is a FIX, a region the account hasn't enabled is a note, and naming only such regions is a FIX too (with `-org`, a note) |
| `-json` | off | JSON output |
| `-no-fix` | off | hide fix commands |
| `-min-usd` | 0.50 | hide priced findings under this many dollars a month. Orphan alarms, unused secrets, empty hosted zones, EC2 detailed monitoring and orphan backups count by their region's total, so 200 alarms at $0.10 show. The report says how many it hid and what they cost together, by check, and a hidden finding is never counted as fixed |
| `-snapshot-age` | 90 | age, in days, before a snapshot, AMI or RDS snapshot is reported |
| `-stopped-days` | 7 | days stopped before an instance is reported |
| `-secret-days` | 90 | days without a read before a secret is reported |
| `-min-log-gib` | 1 | never-expiring log groups this big are listed one by one; smaller ones are grouped |
| `-concurrency` | 6 | regions scanned at the same time |
| `-timeout` | 10m | stop after this long; the report then shows what was read and lists the rest under "Couldn't check" (`skipped` in `-json`), stderr says it is incomplete, the run is not saved, and a CI gate exits 1. The text, HTML and Slack summary then start with an "Incomplete scan" line and `-json` has `"incomplete": "timeout"` (`"interrupted"` after Ctrl-C), `-redact` copies included; a cut during the `-creators` lookups marks it too, but that run is still saved (its findings were all read), and stderr says so instead of calling the report incomplete. Ctrl-C (or SIGTERM) during the scan does the same but exits 130 (143); a second Ctrl-C quits at once |
| `-timeout` | 10m | stop after this long; the report then shows what was read and lists the rest under "Couldn't check" (`skipped` in `-json`), stderr says it is incomplete, the run is not saved, and a CI gate exits 1. The text, HTML and Slack summary then start with an "Incomplete scan" line and `-json` has `"incomplete": "timeout"` (`"interrupted"` after Ctrl-C), `-redact` copies included; a cut during the `-creators` lookups marks it too, but that run is still saved (its findings were all read). Ctrl-C (or SIGTERM) during the scan does the same but exits 130 (143); a second Ctrl-C quits at once. An AWS login that expires during the scan stops it the same way at the first read AWS refuses for it, with `"incomplete": "credentials"` and a stderr line that says to log in again ([details](ci.md#a-scan-cut-short)) |
| `-timeout` | 10m | stop after this long; the report then shows what was read and lists the rest under "Couldn't check" (`skipped` in `-json`), stderr says it is incomplete, the run is not saved, and a CI gate exits 1. The text, HTML and Slack summary then start with an "Incomplete scan" line and `-json` has `"incomplete": "timeout"` (`"interrupted"` after Ctrl-C), `-redact` copies included; a cut during the `-creators` lookups marks it too, but that run is still saved (its findings were all read). Ctrl-C (or SIGTERM) during the scan does the same but exits 130 (143); a second Ctrl-C quits at once. An AWS login that expires during the scan stops it the same way once a second read is refused for it, with `"incomplete": "credentials"` and a stderr line that says to log in again ([details](ci.md#a-scan-cut-short)) |
| `-ignore-file` | `./.costhound.yaml` | [acknowledged findings](#acknowledging-findings-in-costhoundyaml); `none` turns it off |
| `-version` | off | print the version and plan, then exit |
| `-license` | | Pro/Team key, or a file holding it (also `$COSTHOUND_LICENSE`) |
| `-html` | | Pro: write the interactive HTML report to this file |
| `-usage-days` | 14 | days of CloudWatch usage to judge a resource by |
| `-min-ingest-gib` | 10 | list log groups ingesting at least this much a month |
| `-no-cost-explorer` | off | skip the Cost Explorer reads for data-transfer spend and underused commitments ($0.01 per request) |
| `-pro-preview` | off | Does nothing now: the official release runs every check without a key. |
| `-usage-days` | 14 | Pro: days of CloudWatch usage to judge a resource by |
| `-min-ingest-gib` | 10 | Pro: list log groups ingesting at least this much a month |
| `-no-cost-explorer` | off | Pro: skip Cost Explorer reads for underused commitments, data-transfer charges and cost anomalies (about $0.01 per request) |
| `-pro-preview` | off | With the official binary on Free, also show how many more findings Pro would find and their estimated monthly value. See [Preview Pro](plans.md#preview-pro-on-your-aws-account). |
| `-no-history` | off | Pro: don't save this run or compare it with the last one |
| `-history-dir` | `costhound/runs` in your config folder | Pro: where runs are kept |
| `-org` | off | Team: scan every active account of the AWS Organization |
| `-org-role` | `CosthoundReadOnly` | Team: role assumed in each member account |
| `-org-accounts` | all | Team: only these account IDs |
| `-slack-webhook` | | Team: post a summary to this webhook (also `$COSTHOUND_SLACK_WEBHOOK`) |
| `-fail-over` | | Team: exit with code 3 when waste is at least this many $/month |
| `-fail-on-new` | off | Team: exit with code 3 when there is new priced waste since the last run |
| `-fail-on-unowned` | | Team: exit with code 3 when waste on resources with no owner tag is at least this many $/month |
| `-fail-scope` | all | Team, with `-tf-state`: the CI gates count only the waste in those state files (`terraform`) or in none of them (`outside`) |
| `-redact` | off | Pro: print a copy to share outside the account (see [Sharing a report](#sharing-a-report-pro)) |
| `-redact-full` | | Pro: with `-redact`, also save the full JSON report to a new file; the redacted copy holds its SHA-256 |
| `-redact-key` | your config folder | Pro: the key `-redact` uses, made on first use |
| `-redact-map` | | Pro: with `-redact`, also write token → original to this file |
| `-ics` | | Pro: also write the cost-cliff calendar to this file (iCalendar) |
| `-creators` | off | Pro: for findings with no owner tag, ask CloudTrail's 90-day event history who created the resource, and leave out empty hosted zones made in the last 24 hours (CreateHostedZone); needs [`iam-policy-creators.json`](../iam-policy-creators.json) (see [Safety](permissions.md#safety)); not with `-org` yet |
| `-tf-state` | | Team: a Terraform/OpenTofu state file, or a folder of them, to mark what is managed in code (repeat for more) |
| `-sign` | | Pro: also write the JSON report to this file, and its signature (made with your key) to `<file>.sig` |
| `-sign-key` | your config folder | Pro: the signing key for `-sign` (make it with `costhound keygen`) |

</details>

## HTML reports (Pro and Team)

Run `costhound -html report.html` and open the file in your browser. The report includes charts, filters, a savings calculator and CSV export. [Live demo](https://costhound.dev/demo.html).

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/demo-dark.svg">
    <img src="assets/demo-light.svg" width="880" alt="Example run: estimated waste of $1,248.20 a month, an RDS database billed for extended support and an unattached EBS volume, each with its owner and fix, and $702.40 of verified savings so far">
  </picture>
</p>

## Verified savings (Pro and Team)

The verified-savings ledger also feeds a monthly report. A finding held back because a read failed, and fixed while that read still fails, is not booked: costhound cannot verify it.

```
costhound savings -month YYYY-MM -history-dir DIR -json -html FILE
```

It shows the fixes verified in that month, what they save per month, saved so far this month and since the first fix, the top fixes, and fixes that came back, across the AWS, Azure and GCP history on this machine. `-html` writes a one-page, self-contained summary to share. It needs Pro or Team.

### One view across clouds

```
costhound summary -history-dir DIR -json -html FILE
```

One screen of the latest saved scan of every AWS account, Azure subscription set and GCP project set already on this machine: per-cloud and overall totals, the top 10 findings by $/month, scopes whose last scan is older than 7 days, and the verified-savings ledger total. It reads only local history; it does not call the clouds. `-html` writes a self-contained page. It needs Pro or Team.

## Finding IDs, confidence and evidence

Each finding carries a stable ID (`ch_8f3a1c90d2`, the same in every run), a
confidence (high, medium, low) with the reason, and the facts behind it.
`costhound explain <id>` prints all of it: the price, the evidence, the
read-only AWS calls it came from, the fix, and a ready-to-paste
acknowledgement.

```
costhound -json > report.json
costhound explain ch_8f3a1c90d2 -from report.json
```

## Owners

Each finding names its owner: the owner tag on its resource (`owner`, `team`,
`created-by` or `contact`, in any spelling such as `Owner` or `Created_By`),
else the CloudFormation stack, Kubernetes namespace or Kubernetes cluster that made it, or (with `-tf-state`) the Terraform state file that manages it. A disk, load balancer or control-plane log group (`/aws/eks/<cluster>/cluster`) left by a Kubernetes cluster that EKS no longer has in its region is marked as left behind, rather than "may just be scaled to zero". The report
adds up the waste per owner and starts with the unowned part: waste on
resources with no owner tag, so nobody to ask.

Tags come from the scan's own describe calls where they return them (EC2,
Secrets Manager, API Gateway stages, Global Accelerator) and from `tag:GetResources` for the rest. costhound keeps only
the owner tags and drops every other tag value as soon as it reads it. Your own
keys go first, in `.costhound.yaml`:

```yaml
owner_tags: [squad, cost-owner]
owners:                    # one name for each owner's spellings, in any case
  payments: [pay-team, payments@example.com, payments-prod]
```

Team: the Slack summary leads with the unowned waste and the biggest owners,
and `-fail-on-unowned 200` fails CI once $200/month of waste has nobody to ask.

## Cheaper ways to run what you already use (Pro)

Some savings aren't waste: you use the thing, but there is a cheaper way to run it. The report lists these as options. Each shows what it costs you now and what the alternative would cost, both from your own measured usage and the live price list, plus the hours of upkeep a month the alternative takes and what you give up. Options are estimates, so they never count toward the waste total, the diff, the savings ledger, `costhound summary` or a CI gate. `-json` lists them under `options`.

The first one: a NAT gateway that a NAT instance could replace. costhound measures the traffic both ways and the busiest 5 minutes, picks the smallest Graviton (t4g) instance whose steady bandwidth is twice that peak, and prices it with an 8 GiB gp3 disk. A gateway too busy for a t4g.large gets no option. The NAT option also covers Azure NAT Gateway and Google Cloud NAT.

The second: a provisioned MSK cluster that Kafka on EC2 could replace. costhound totals bytes in per broker over the usage window, keeps MSK broker and storage on one side, and on the other the same broker count and disks on matching EC2 types, three KRaft controllers on m7g.medium, and cross-zone replication for factor three. Idle clusters, tiered storage, gaps in the metrics or heavy replication traffic that wipes out the saving get no option.

The third: custom CloudWatch Logs—and on GCP, the same trade for Cloud Logging—that self-hosted Grafana Loki on EKS or GKE could replace. costhound keeps only log groups you own (not `/aws/` or VPC flow logs), totals ingest and stored GiB from the usage window, sizes the cluster from Grafana's published p90 tiers, and prices EKS, m7g.xlarge nodes, ingester WAL disks, S3 object storage and cross-zone replication on one side against CloudWatch ingest and storage on the other. Small regions, missing prices or ingest above 30 TB a day get no option.

The fourth: a provisioned MSK cluster small enough that MSK Serverless would cost less. costhound reads client bytes in and out, peak throughput, partition count and disk use from CloudWatch, compares provisioned broker and storage prices to the Serverless cluster, partition, traffic and storage rates, and only suggests a move when the saving is at least fifty dollars a month and twenty percent of what you pay now. Idle clusters, tiered or Express brokers, traffic above half the Serverless quotas, missing metrics or prices, or a modest cluster on which the fixed Serverless cluster charge would eat the saving get no option.

## Cost-cliff calendar (Pro)

The report lists every date in the next 24 months when a resource will cost more or less if nothing changes: RDS and Aurora, EKS, ElastiCache and OpenSearch versions leaving standard support, the year-3 price step of extended support, and the upgrades AWS forces when extended support ends (or when standard support ends, where extended support is turned off). On Team, it also lists each Reserved Instance and Savings Plan as it ends, when what it covers goes back to On-Demand rates, unless a renewal is queued for all of it. Each line has the monthly change for that resource, what happens if you do nothing, and where the date comes from: an AWS API, or AWS's published schedule. A running total shows how the monthly bill moves. `-json` has them all under `upcoming`, and `-ics cliffs.ics` writes them as a calendar: one all-day event per cliff with a reminder two weeks ahead, and one per month that changes the bill. Events keep their identity when AWS moves a date, so importing the file again updates them; to subscribe from a calendar app, publish the file from your CI job to a private URL. Team: the Slack summary names the cliffs of the next 30 days.

## Terraform state (Team)

`costhound -tf-state infra/` (and the same flags on `costhound azure` / `costhound gcp`) reads Terraform or OpenTofu state you have locally: a state file, `terraform show -json` output, or a folder of them (for remote state, run `terraform state pull > prod.tfstate` first). Each finding the state manages gets its address. Its fix then says what to change in code, because a CLI change would drift and the next apply would undo it. Fix bundles leave it out, and the report splits the waste: in Terraform (fix it in code) and in none of the state files given. State holds secrets in plain text, so costhound reads only addresses and resource IDs from it, keeps nothing else, and never fetches state itself.

In CI, `-fail-scope terraform` makes `-fail-over`, `-fail-on-new` and `-fail-on-unowned` count only the waste in the state files given (a repo's own pipeline, which fixes it in its code); `-fail-scope outside` counts only the waste in none of them (what was made by hand).

## Sharing a report (Pro)

`costhound -redact` prints a copy you can hand to a consultant, an auditor or a vendor. Account IDs, resource IDs and names, ARNs, addresses and owners become tokens keyed with a secret only you hold (`-redact-key`, made on first use): the same resource gets the same token in every report, and nobody without the key can tell what it was. Owners, creators and resource names are tokenized whatever their length (`ops`, `vm1`); only short words in free text stay readable. Fix commands, facts and acknowledgement notes are left out. If any collected name or ID would still show, nothing is printed. `-redact-map tokens.json` writes the token list for you to keep. Exact totals and dates can still point to the account.

Use `-redact-full` to save the full report from the same scan. It must be a new file: costhound won't overwrite one. The redacted copy records that file's SHA-256 in `redaction.commitment`. Keep `full.json` private. The two lines below print the same hash, which shows the copy came from that report (on macOS 14 or earlier, use `shasum -a 256 full.json`).

```sh
costhound -redact -redact-full full.json -json > redacted.json
sha256sum full.json
jq -r '.redaction.commitment' redacted.json
```

### Signed reports

`costhound keygen` makes your own signing key, which stays with you, and a public key file, `report-signing.pub`: give that to whoever checks your reports. `costhound -sign report.json` (Pro) writes the JSON report and `report.json.sig`. `costhound verify -key their.pub report.json` (free) says whether the report is exactly what the key's holder signed, and spells out what a signature can't prove: that the scan saw everything, or that a finding is right. The signature also carries the costhound version, the binary's SHA-256 (compare it with the release's `SHA256SUMS`) and the run ID (the text report's CloudTrail command uses it to check the run changed nothing). With `-redact`, the signed copy is the redacted one.

## Acknowledging findings in .costhound.yaml

Keep a `.costhound.yaml` in git for the waste you've decided to keep. Those
findings move out of the total, Slack and the CI gate, but are still listed.
When `until` passes, they come back. Rules that match nothing are reported so
the file stays clean.

```yaml
ignore:
  - id: ch_8f3a1c90d2           # one finding
    reason: kept for the yearly audit
    owner: platform-team
    until: 2027-03-01
  - check: lambda-x86           # a whole check
    reason: arm64 migration planned for Q2
  - check: unattached-ebs       # a pattern, optionally per account/region
    resource: "vol-0abc*"
    region: eu-west-1
    reason: restore drills
```

## How it works

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/flow-dark.svg">
    <img src="assets/flow-light.svg" width="880" alt="How it works: 1 scan with read-only APIs on your machine, 2 price from the cloud's own price list, 3 fix with a script that backs up, verifies and rolls back, 4 prove the saving on the next scan">
  </picture>
</p>

Other checks look for databases, caches and VMs a size bigger than their peaks · disks paying for speed they never use · old versions billed extra for extended support · cheaper versions of the same thing (gp3, Graviton, newer instance types) · storage and logs that grow forever · network charges with a free alternative · licences you already own · the clouds' own advisor tips, most of them priced, without duplicates. [Every check, generated from the code](checks.md).

- The next scan checks each fix and counts it once in the savings ledger. See [verified savings](#verified-savings-pro-and-team).
- A failed read or a gap in the metrics can hold a finding back. Each finding shows its confidence and evidence.
- If costhound exits with an internal error, rerun with `COSTHOUND_DEBUG=1` to capture a stack trace for your bug report.
- Pro writes scripts you can review and run. See [fix bundles](fix-bundles.md) for checks, backups and rollback.
- Owners come from tags or, when requested, from whoever created the resource. Team also shows whether Terraform manages it.
- Scans use read-only APIs and run locally without an account or telemetry. See [Safety](permissions.md#safety) for details.
- Pro and Team bring AWS, Azure and Google Cloud together with one summary and savings ledger.
