# GitHub Action

Run a read-only costhound scan in GitHub Actions. The action downloads the release binary for the runner (its `.gz` when the release has one), checks it against the release's `SHA256SUMS`, runs one scan and writes the JSON report to a file. The job summary shows the waste per check. The action never runs `costhound apply`.

## AWS with OIDC (no stored AWS keys)

```yaml
# .github/workflows/costhound.yml
name: costhound

on:
  schedule:
    - cron: "0 6 * * 1"
  workflow_dispatch:

permissions:
  id-token: write   # OIDC login to AWS
  contents: read

jobs:
  scan:
    runs-on: ubuntu-latest
    steps:
      - uses: aws-actions/configure-aws-credentials@v4
        with:
          role-to-assume: ${{ secrets.AWS_ROLE_ARN }}
          aws-region: us-east-1

      - uses: ThePun1sh3R/costhound@vX.Y.Z   # pin a release tag or a commit SHA
        id: costhound
        with:
          args: -regions us-east-1,eu-west-1
          license: ${{ secrets.COSTHOUND_LICENSE }}   # optional: Pro or Team

      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: costhound-report
          path: costhound-report.json
```

The role needs the read-only [`iam-policy.json`](../iam-policy.json) (add [`iam-policy-pro-services.json`](../iam-policy-pro-services.json) for every check). It trusts GitHub's OIDC provider, limited to your repository and branch:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "arn:aws:iam::<account id>:oidc-provider/token.actions.githubusercontent.com" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": { "token.actions.githubusercontent.com:aud": "sts.amazonaws.com" },
      "StringLike": { "token.actions.githubusercontent.com:sub": "repo:<owner>/<repo>:ref:refs/heads/main" }
    }
  }]
}
```

Check the trust conditions in your own setup before you use them.

## Inputs

| Input | Default | What it does |
|---|---|---|
| `cloud` | `aws` | `aws`, `azure` or `gcp`. Azure and Google Cloud are in preview. |
| `args` | | Extra flags, separated by spaces or new lines. Quotes aren't supported. The action adds `-json`. A word that is not a flag or a flag's value fails the step with exit 2; write on/off flags bare (`-fail-on-new`, not `-fail-on-new true`). |
| `version` | the tag you pinned, else the latest release | The costhound release to run, `vX.Y.Z`. |
| `license` | | A Pro or Team key from a secret. The action masks it. Without one, the free plan runs: every check, one account, subscription or project. |
| `report` | `costhound-report.json` | Where the JSON report goes. |
| `summary` | `totals` | `totals`: checks, counts and $ only. `findings`: also regions and resource names (don't use it on a public repository). `none`: no summary. |

## Outputs

| Output | Value |
|---|---|
| `exit-code` | `0` ok, `3` a CI gate failed, `1` or `2` an error |
| `report` | Path of the JSON report |
| `total-monthly-usd` | Estimated waste in $/month |
| `findings` | Number of findings |
| `incomplete` | `true` when `-timeout`, a stop signal or an expired AWS login cut the scan short, or a Google Cloud project could not be read (`"incomplete": "unread-project"`); the job summary heading says so too; empty after a full scan |

The action reads `total-monthly-usd`, `findings` and `incomplete` from the report with `jq`. GitHub-hosted runners have it; on a self-hosted runner without `jq` they stay `0`, `0` and empty.

The step exits with costhound's exit code, so a Team gate (`-fail-over`, `-fail-on-new`, `-fail-on-unowned`) fails the job. See [CI gates](ci.md). Without a gate, a scan cut by `-timeout` (AWS, Azure and Google Cloud) or by an expired AWS login, or a Google Cloud scan with a project it could not read, still exits 0: check `steps.<id>.outputs.incomplete == 'true'` to fail or retry on it. Azure and Google Cloud log in with `azure/login` or `google-github-actions/auth` first, as in [`docs/ci/`](ci/).

The JSON report names accounts and resources, so the action writes it to a file and never to the log. Upload it as an artifact only if everyone who can read the workflow's artifacts may see it.
