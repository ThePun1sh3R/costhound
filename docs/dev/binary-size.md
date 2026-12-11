# What fills the binary

The release binary was 191.5 MB up to v0.13.2. One change to the HTML report brought it to 69.3 MB (20.2 MB as the `.gz` download). This page keeps the measurement that found it.

Measured on the official build (`-tags pro`) for linux/amd64, Go 1.27.4, with `make release`. 1 MB is 1,000,000 bytes.

| Build | Size | gzip -9 |
|---|---|---|
| Release binary, v0.13.2 | 191.5 MB | 42.8 MB |
| Release binary, after the change | 69.3 MB | 20.2 MB |
| v0.13.2 without `-s -w` (debug info and symbol table kept) | 265.9 MB | |
| Open-source build (`go install`, stripped) | 35.9 MB | 10.7 MB |

The rest of this page describes the 191.5 MB binary.

By section: machine code 108.4 MB, function tables for stack traces (`.gopclntab`) 54.4 MB, type information 18.5 MB, read-only data 6.8 MB, other data 3.5 MB.

## By package

`go tool nm -size` names 115.1 MB of code and data symbols. The function tables and type information have no per-package symbols; they grow with the code, so the shares below hold for them too.

| Share of the named symbols | Size | What |
|---|---|---|
| 79.5% | 91.5 MB | AWS SDK service clients (75 services: client, types and schemas) |
| 7.1% | 8.2 MB | linker tables (`go:func.*`) |
| 6.5% | 7.5 MB | costhound's own code |
| 5.4% | 6.2 MB | Go standard library and runtime |
| 1.5% | 1.7 MB | everything else (AWS SDK core, Azure SDK, YAML and the rest) |

Top 15 packages (an SDK service counts with its `types` and `schemas` packages):

| # | Package | Size |
|---|---|---|
| 1 | aws-sdk-go-v2/service/ec2 | 19.8 MB |
| 2 | aws-sdk-go-v2/service/glue | 6.1 MB |
| 3 | aws-sdk-go-v2/service/sagemaker | 5.9 MB |
| 4 | aws-sdk-go-v2/service/cloudfront | 4.1 MB |
| 5 | aws-sdk-go-v2/service/s3 | 3.0 MB |
| 6 | aws-sdk-go-v2/service/rds | 2.1 MB |
| 7 | costhound/internal/azure | 1.9 MB |
| 8 | aws-sdk-go-v2/service/bedrock | 1.8 MB |
| 9 | aws-sdk-go-v2/service/route53 | 1.7 MB |
| 10 | aws-sdk-go-v2/service/lightsail | 1.7 MB |
| 11 | costhound/internal/gcp | 1.6 MB |
| 12 | aws-sdk-go-v2/service/redshift | 1.6 MB |
| 13 | aws-sdk-go-v2/service/ecs | 1.5 MB |
| 14 | aws-sdk-go-v2/service/bedrockagent | 1.5 MB |
| 15 | aws-sdk-go-v2/service/directconnect | 1.4 MB |

## Why the SDK is that big

The binary holds every operation of every service client it imports, not only the ones costhound calls: all 830 EC2 operations, 426 of SageMaker, 301 of Glue. The Go linker drops unused methods only when nothing in the program can look a method up by name at run time. `text/template` can, and the HTML report of the official build used it to fill two placeholders. It was the only such caller in the program (`go build -ldflags=-dumpdep`). The open-source build has no HTML report (and fewer checks) and is 35.9 MB.

The HTML report now cuts its page at the two placeholders with plain string code and writes the same bytes as before. With the linker dropping unused operations again, the binary is 69.3 MB.

## Embedded files

All `//go:embed` files together are 0.3 MB, so there is nothing to gain there: 102 fix-bundle scripts (208,803 bytes), `report.html` (29,630), `cloud_report.html` (23,879), `dashboard.html` (16,427), `summary_report.html` (9,362), `iam-policy.json` (8,123), `iam-policy-pro-services.json` (2,082). The price tables are Go code, not embedded files, and are small.

## Keeping it small

- Two tests in `binsize_test.go` fail when a non-test Go file imports `text/template` or `html/template` or calls a method lookup (`Method`, `Methods`, `MethodByName`), or when either build links a template package through a dependency. Fill placeholders with plain string code instead.
- `make release` fails when a binary is over 100,000,000 bytes (`MAX_BINARY_BYTES` in the Makefile). That also catches what the tests can't see: a dependency that looks methods up by name without a template package.
- The release also ships a `.gz` of each binary and the installer prefers it: 20.2 MB to download.
- The service clients are probably still the largest part (not measured since the change). A client can only go when no check needs that service.
- Not worth it: compressing embedded files (0.3 MB in total), and executable packers, which slow every start and trip virus scanners.

## Measure it again

```
go build -tags pro -trimpath -o /tmp/costhound-full .
go tool nm -size -sort size /tmp/costhound-full | head -40
```
