# Install costhound

## Linux, macOS and AWS CloudShell

```sh
curl -fsSL https://raw.githubusercontent.com/ThePun1sh3R/costhound/main/install.sh | sh
```

The installer selects the binary for your operating system and CPU, downloads it from GitHub Releases and checks its SHA-256 sum before installing. It supports Intel and ARM 64-bit Linux and Mac systems. It uses `sha256sum` or `shasum` to verify the download.

By default, it installs to `~/.local/bin`. Set `COSTHOUND_INSTALL_DIR` to use another directory. If your terminal can't find `costhound`, add the install directory to your PATH. For the default directory, run:

```sh
export PATH="$HOME/.local/bin:$PATH"
```

Pin a version with `COSTHOUND_VERSION` (for example `v0.3.0`):

```sh
curl -fsSL https://raw.githubusercontent.com/ThePun1sh3R/costhound/main/install.sh | COSTHOUND_VERSION=v0.3.0 sh
```

## Homebrew

```sh
brew install thepun1sh3r/costhound/costhound
```

The formula installs the same release binary as the installer, checked against its SHA-256 sum. Update with `brew upgrade costhound`.

## Docker

```sh
docker run --rm ghcr.io/thepun1sh3r/costhound -version
```

The image holds only the release binary on a minimal base with no shell, and runs as a non-root user. Images exist for Intel and ARM Linux; pin a release with `ghcr.io/thepun1sh3r/costhound:vX.Y.Z`. Give the container short-lived AWS credentials through the environment rather than mounting `~/.aws`:

```sh
eval "$(aws configure export-credentials --profile <name> --format env)"
docker run --rm -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_SESSION_TOKEN \
  -e AWS_REGION=us-east-1 ghcr.io/thepun1sh3r/costhound
```

For Pro or Team, add `-e COSTHOUND_LICENSE`. The text or `-json` report prints to your terminal. Files such as `-html` reports and the run history stay inside the container unless you mount a folder and point those flags at it.

## GitHub Actions

See [GitHub Action](github-action.md).

## Windows

Download the Windows `.exe` from [Releases](https://github.com/ThePun1sh3R/costhound/releases). In PowerShell, go to the download folder and run the file with `.\` in front of its name. For example, rename it to `costhound.exe` after verification and run `.\costhound.exe`. Put it on your PATH to run `costhound` from any folder.

## Go

```sh
go install github.com/ThePun1sh3R/costhound@latest
```

This installs the free build. Use a release binary for Pro or Team. Make sure your Go binary directory is on your PATH.

## Verify a manual download

Download the binary and `SHA256SUMS` from the same [release](https://github.com/ThePun1sh3R/costhound/releases). From the download directory, run the matching command.

Linux with GNU coreutils:

```sh
sha256sum -c SHA256SUMS --ignore-missing
```

On macOS, compute the binary's hash and compare it with its line in `SHA256SUMS`:

```sh
shasum -a 256 ./costhound_v0.3.0_darwin_arm64
```

On Windows, compare the SHA-256 hash in PowerShell with the entry for that `.exe` in `SHA256SUMS`:

```powershell
Get-FileHash -Algorithm SHA256 './costhound_v0.3.0_windows_amd64.exe'
```

Keep the binary only if the hash matches. On Linux and macOS, make the verified file executable before running it.

See the [first scan](../README.md#first-scan) and [AWS permissions](permissions.md) to get started.
