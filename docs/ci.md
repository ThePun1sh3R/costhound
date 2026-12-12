# CI gates (Team)

Run costhound in GitHub Actions and fail the job when waste crosses a limit. Team only. Copy the workflow for your cloud from [`docs/ci/`](ci/) into `.github/workflows/`.

The [costhound GitHub Action](github-action.md) does the install, checksum check, scan and job summary in one step; the workflows below do the same steps by hand.

## Gates and exit codes

| Flag | Fail when | Exit |
|---|---|---|
| `-fail-over N` | priced waste ≥ N $/month | **3** |
| `-fail-on-new` | priced waste that is new since the last run | **3** |
| `-fail-on-unowned N` | waste with no owner tag/label ≥ N $/month | **3** |
| `-slack-webhook URL` | (optional) post a summary; also `$COSTHOUND_SLACK_WEBHOOK` | failed post warns only |
| `-fail-scope` | all three clouds, with `-tf-state`: count `all` (default), `terraform`, or `outside` | used by the three gates |

Unset gates and no webhook → exit 0. A Pro or free key ignores the Team flags (prints a note, still exits 0).

With any gate set, costhound exits **1** when an AWS, Azure or GCP scan hit `-timeout`, when the AWS login expired during the scan, after an AWS region, check, account-level read or `-creators` lookup stops at an internal error, when an AWS read failed (below), or when an Azure or GCP scan is incomplete due to unread or failed sources. A scan cut by Ctrl-C or SIGTERM exits 130 (143 after SIGTERM), gates or not.

AWS failed reads: a gate that would pass exits **1** instead when a read was lost, because the waste it would have found is missing. stderr names the first three: `CI gate skipped: N read(s) failed (throttled/network/credentials): ec2:DescribeVolumes in us-east-1, ...; see "Couldn't check" ("skipped" in -json)`.

- Counts: throttling and request timeouts (the codes the AWS SDK retries: `Throttling`, `ThrottlingException`, `RequestLimitExceeded`, `TooManyRequestsException`, `LimitExceededException`, `SlowDown`, `PriorRequestNotComplete`, `RequestTimeout`, ...), an AWS server error (`ServiceUnavailable`, `InternalFailure`, `InternalError`, ...), a network error (no AWS answer or one that can't be read: DNS, timeout, connection reset, a region access check that ran out of time), and credentials that expired or went invalid mid-scan (`ExpiredToken`, `ExpiredTokenException`, `RequestExpired`, `InvalidClientTokenId`, `InvalidAccessKeyId`, `InvalidToken`, `UnrecognizedClientException`).
- With `-org`, a member account that couldn't be scanned at all for one of those reasons counts too (its role's AssumeRole was throttled, say). An account whose role is denied is left out as before.
- Any failed read counts today, also a read of one bucket, function or node group: costhound records most of those for their region. A read fails only after the SDK's 8 attempts, about a minute of steady throttling.
- Doesn't count: access denied (also an HTTP 401 or 403 with no AWS error code), a region or service that needs an opt-in or a subscription (`OptInRequired`, `AuthFailure`), a service that is off, a region named in `-regions` that the account hasn't enabled (it is not scanned), and the reads that only add an owner or a creator to a finding (`tag:GetResources`, `cloudtrail:LookupEvents`). The gate judges what was read, as before.
- An error code costhound doesn't know doesn't count either. So a new harmless AWS code can't fail every nightly; the price is that a new kind of real failure passes until costhound knows it.
- A gate that already fails on what was read still exits **3**: the failed read only replaces a pass.
- A name in `-regions` that AWS doesn't list (a typo, or a region of another AWS partition) stops the run with exit **2** before anything is scanned; a region the account hasn't enabled is skipped and doesn't count.

`-fail-on-new` needs a previous run in `-history-dir`. With no previous run (or `-no-history`), all three clouds say so on stderr and fail nothing. If the history cache is missed (evicted or first run), `-fail-on-new` has nothing to compare with and will not catch new waste — keep `.costhound-runs` warm with a daily schedule (workflows below), or store it on a branch/artifact yourself.

## Outputs and history

- `-json > report.json` → write JSON to a file and upload it with the HTML (never print JSON on stdout: job logs would carry account, resource names and owners).
- `-html report.html` → interactive HTML (Pro/Team); upload it as an artifact.
- `-history-dir DIR` → compare and save runs (default: config dir `costhound/runs`). Persist `DIR` between workflow runs with `actions/cache` (workflows below use a daily cron and include `${{ github.run_attempt }}` in the cache key so a re-run does not restore that attempt's own empty history) or an artifact, or `-fail-on-new` has nothing to compare.

## License

Put a Team key in the GitHub secret `COSTHOUND_LICENSE`. costhound reads `$COSTHOUND_LICENSE` (or `-license`). Never echo the secret or print it in logs.

## Install

The workflows use the one-line installer (it downloads the release binary and checks `SHA256SUMS` the same way [`install.sh`](../install.sh) does):

```
curl -fsSL https://raw.githubusercontent.com/ThePun1sh3R/costhound/main/install.sh | sh
```

Pin with `COSTHOUND_VERSION=vX.Y.Z` if you want a fixed release. Default install dir is `~/.local/bin` (add it to `PATH` / `$GITHUB_PATH`).

## Cloud login (no long-lived cloud secrets)

### AWS — [`docs/ci/aws.yml`](ci/aws.yml)

- `aws-actions/configure-aws-credentials` with OIDC (`role-to-assume`).
- Attach this repo’s read-only [`iam-policy.json`](../iam-policy.json) to the role.
- Trust: GitHub’s OIDC provider → your role. **Check this in your setup** (account, repo, branch conditions).

### Azure — [`docs/ci/azure.yml`](ci/azure.yml)

- `azure/login` with OIDC (`client-id`, `tenant-id`, `subscription-id`).
- Then `costhound azure -auth cli …`. After `azure/login`, the Azure CLI is signed in; `-auth cli` works non-interactively on Team (Pro refuses a service-principal token even via CLI).
- `-auth service-principal` needs `-client-id` and `$AZURE_CLIENT_SECRET` (a long-lived secret). Prefer OIDC + `-auth cli` in Actions.
- Federated credential on the app registration: **check this in your setup**.

### GCP — [`docs/ci/gcp.yml`](ci/gcp.yml)

- `google-github-actions/auth` with Workload Identity Federation, then Application Default Credentials.
- Team allows service-account ADC; set `-quota-project` (or `$GOOGLE_CLOUD_QUOTA_PROJECT`).
- WIF pool/provider and SA bindings: **check this in your setup**.

## Secrets / vars (all three)

| Name | Required | Use |
|---|---|---|
| `COSTHOUND_LICENSE` | yes | Team key |
| `COSTHOUND_SLACK_WEBHOOK` | no | if set, costhound posts; if empty, no post |
| Cloud OIDC inputs | yes | role ARN / Azure app IDs / GCP WIF — see each workflow |

Tune `-fail-over` / `-fail-on-unowned` and schedule in the copy you commit. Action pins use current major tags (`@v4`, `@v2`); **check this in your setup** if your org pins digests instead.

## A scan cut short

A scan cut by `-timeout` or a stop signal has `"incomplete": "timeout"` (or `"interrupted"`) in the JSON, and its text, HTML and Slack summary start with an "Incomplete scan" line. On Google Cloud, a project that could not be read at all marks the report `"incomplete": "unread-project"` the same way (when no project could be read, the scan stops with exit 1 and no report). With no gate, a scan cut by `-timeout` still exits 0 on all three clouds, so check that field (the [action](github-action.md) sets `incomplete=true`).

If the AWS login expires during a scan (an SSO session or an assumed role's session ran out: `ExpiredToken`, `ExpiredTokenException`), costhound stops once a second read is refused for it, instead of reading on into a report of skips (one refused read alone is a login renewing itself just then: it is a skipped read, and the scan goes on). The JSON then has `"incomplete": "credentials"`, the expired reads are one row under "Couldn't check", nothing is saved, and stderr says to log in again (for SSO: `aws sso login --profile <name>`), or to get fresh keys when they come from `AWS_SESSION_TOKEN` and the other variables, and rerun. Like a `-timeout` cut it exits 0 with no gate and 1 with one. An invalid key (`InvalidClientTokenId`, `UnrecognizedClientException`), a clock that is off (`RequestExpired`) or a denied read doesn't stop the scan.
