# costhound

costhound runs read-only on your machine, finds AWS resources you pay for and don't use, and estimates the waste in dollars. Pro adds Azure and Google Cloud.

[Website](https://costhound.dev) · [Live demo report](https://costhound.dev/demo.html) · [Pricing](https://costhound.dev/pricing)

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/banner-dark.svg">
    <img src="docs/assets/banner-light.svg" width="880" alt="costhound cloud cost report">
  </picture>
</p>

## Install

- **Linux or macOS** (also AWS CloudShell). Run `curl -fsSL https://raw.githubusercontent.com/ThePun1sh3R/costhound/main/install.sh | sh`.
- **Windows**. Download the `.exe` from [Releases](https://github.com/ThePun1sh3R/costhound/releases).
- **Go**. Run `go install github.com/ThePun1sh3R/costhound@latest` for the free build.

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
| Free | 43 AWS checks, with text and JSON reports. |
| Pro | 103 more AWS checks, 108 Azure and 84 Google Cloud checks in preview, HTML reports and fix bundles. |
| Team | 3 more AWS checks, AWS Organization scans, a local dashboard and CI gates. |

[Pricing](https://costhound.dev/pricing)

## Safe by design

- Scans are read-only. costhound refuses every write call before sending it.
- Reports stay on your machine unless you share them. No telemetry.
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

- Free code uses the [MIT license](LICENSE).
- Pro and Team use the commercial license (`LICENSE-PRO`).
