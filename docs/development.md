# Development

```
make test     # unit tests of the free and the official build
make e2e      # runs the real binary against moto (a local AWS emulator), seeded with known waste; never touches real AWS
make release  # official binaries for linux/darwin/windows, a .gz of each + SHA256SUMS in dist/
```

Real-AWS smoke test, on an account you own. It creates tiny tagged waste for about 15 minutes (a few cents), scans it, checks every planted resource was found, then deletes it all, even if a step fails. It refuses to start if the profile's account isn't the account ID you pass:

```
make build && scripts/real-aws-smoke.sh <profile> <account-id>
```

How a scan scales with the size of the account (API calls, CloudWatch metrics, memory), measured on moto with `scripts/scale-moto.sh`: [dev/scale.md](dev/scale.md).
