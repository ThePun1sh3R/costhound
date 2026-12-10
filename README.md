<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/banner-dark.svg">
    <img src="docs/assets/banner-light.svg" width="880" alt="costhound: find the waste on your cloud bill, fix it safely, prove what you saved">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/ThePun1sh3R/costhound/releases"><img src="https://img.shields.io/github/v/release/ThePun1sh3R/costhound?style=flat-square&color=fb923c&label=release" alt="Latest release"></a>
  <img src="https://img.shields.io/github/go-mod/go-version/ThePun1sh3R/costhound?style=flat-square&logo=go&logoColor=white" alt="Go version">
  <img src="https://img.shields.io/badge/scans-read--only-2ea44f?style=flat-square" alt="Read-only scans">
  <img src="https://img.shields.io/badge/telemetry-none-2ea44f?style=flat-square" alt="No telemetry">
  <img src="https://img.shields.io/badge/runs%20on-Linux%20%C2%B7%20macOS%20%C2%B7%20Windows-57606a?style=flat-square" alt="Linux, macOS, Windows">
  <a href="LICENSE"><img src="https://img.shields.io/badge/free%20code-MIT-57606a?style=flat-square" alt="MIT license for the free code"></a>
</p>

<p align="center">
  costhound runs read-only on your machine, finds AWS resources you pay for and don't use,<br>
  and estimates the waste in dollars. Azure and Google Cloud are in preview.
</p>

<p align="center">
  <a href="https://costhound.dev"><b>Website</b></a> ·
  <a href="https://costhound.dev/demo.html"><b>Live demo report</b></a> ·
  <a href="https://costhound.dev/pricing"><b>Pricing</b></a> ·
  <a href="docs/usage.md"><b>Docs</b></a>
</p>

| 🔍 Scan | 💲 Price | 🧰 Fix | ✅ Prove |
|---|---|---|---|
| Read-only API calls, on your own machine. | From the cloud's own price list. | Fix commands to review before you run them. Pro writes scripts that back up, verify and roll back. | Pro and Team: the next scan confirms each fix and counts the saving once. |

## Install

- **Linux or macOS** (also AWS CloudShell). Run `curl -fsSL https://raw.githubusercontent.com/ThePun1sh3R/costhound/main/install.sh | sh`.
- **Windows**. Download the `.exe` from [Releases](https://github.com/ThePun1sh3R/costhound/releases).
- **GitHub Actions**. Use the [costhound action](docs/github-action.md).
- **Go**. Run `go install github.com/ThePun1sh3R/costhound@latest` for the open-source build.

The downloaded binary runs every check free, on one AWS account, Azure subscription or Google Cloud project per run; `go install` builds the open-source 43-check AWS subset.

The installer checks the SHA-256 sum before installing. If `costhound` isn't found, add `~/.local/bin` to your PATH ([details](docs/install.md)).

## First scan

1. **Log in to AWS** as you normally do. Use `aws login`, `aws sso login`, or an AWS profile you've already set up. [AWS permissions](docs/permissions.md).
2. **Run a scan** from your terminal.

   ```sh
   costhound
   ```

   If you use a named profile, run `costhound -profile <name>` with your profile name.

Example output (excerpt)

```text
Estimated waste: $8.00 / month  (about $96.00 / year)

Findings, biggest first:

       $8.00/mo  us-east-1      vol-0123456789abcdef0
      Unattached EBS volumes: gp3, 100 GiB, attached to nothing; created 2026-11-01 (30 days ago)
      ch_42906ff018 · confidence high
```

## See it in your browser

Run this with Pro or Team.

```sh
costhound -html report.html
```

Open `report.html` to sort and filter findings and see what each fix could save. [Live demo](https://costhound.dev/demo.html).

## Plans

| Plan | What you get |
|---|---|
| Free | Most findings priced; unpriced ones say why. 149 AWS checks, 111 Azure and 85 Google Cloud checks in preview. One account, subscription or project per run. Text and JSON reports. |
| Free | Every check, priced: 150 AWS checks, 111 Azure and 86 Google Cloud checks in preview. One account, subscription or project per run. Text and JSON reports. |
| Pro | Fix bundles with a backup and a rollback, a ledger of verified savings, HTML, signed and redacted reports, the cost-cliff calendar, who created it (CloudTrail). Up to 3 accounts, subscriptions or projects. |
| Team | A whole AWS Organization, Azure tenant or list of GCP projects, CI gates, Slack, Terraform mapping and a local dashboard. |
| Free | 43 AWS checks, with text and JSON reports. |
| Pro | 103 more AWS checks, 108 Azure and 85 Google Cloud checks in preview, HTML reports and fix bundles. |
| Pro | 104 more AWS checks, 108 Azure and 84 Google Cloud checks in preview, HTML reports and fix bundles. |
| Pro | 103 more AWS checks, 112 Azure and 85 Google Cloud checks in preview, HTML reports and fix bundles. |
| Team | 3 more AWS checks, AWS Organization scans, a local dashboard and CI gates. |

[Pricing](https://costhound.dev/pricing)

## Safe by design

- Scans are read-only, including Azure transfer spend (`Microsoft.CostManagement/query/read`). costhound refuses every write call before sending it.
- Reports stay on your machine unless you share them. No telemetry.
- An AWS scan's CloudWatch and Cost Explorer reads cost a few cents, billed by AWS to the scanned account: [details](docs/plans.md#plans-and-checks).
- You review each fix and decide whether to run it.

## More

- [Installation and download checks](docs/install.md)
- [Commands, flags and reports](docs/usage.md)
- [Permissions and safety](docs/permissions.md)
- [Fix bundles](docs/fix-bundles.md)
- [How prices are estimated](docs/prices.md)
- [Plan details and AWS checks](docs/plans.md)
- [All checks by cloud and plan](docs/checks.md)
- [Azure setup and checks](docs/azure.md)
- [Google Cloud setup and checks](docs/gcp.md)
- [CI gates](docs/ci.md)
- [Development](docs/development.md)

## License

- The open-source code (`go install`) uses the [MIT license](LICENSE).
- The rest of the official release, free plan included, uses the commercial license (`LICENSE-PRO`).
