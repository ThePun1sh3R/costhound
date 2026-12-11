# Install costhound

## Linux, macOS and AWS CloudShell

```sh
curl -fsSL https://raw.githubusercontent.com/ThePun1sh3R/costhound/main/install.sh | sh
```

The installer selects the binary for your operating system and CPU, downloads it from GitHub Releases and checks its SHA-256 sum before installing. It supports Intel and ARM 64-bit Linux and Mac systems. It uses `sha256sum` or `shasum` to verify the download. When the release has a gzipped binary (`.gz`, a much smaller download) and `gunzip` is installed, the installer downloads that one, checks it, unpacks it and checks the unpacked binary too. Otherwise it downloads the plain binary.

By default, it installs to `~/.local/bin`. Set `COSTHOUND_INSTALL_DIR` to use another directory. If your terminal can't find `costhound`, add the install directory to your PATH. For the default directory, run:

```sh
export PATH="$HOME/.local/bin:$PATH"
```

Pin a version with `COSTHOUND_VERSION` (for example `v0.3.0`):

```sh
curl -fsSL https://raw.githubusercontent.com/ThePun1sh3R/costhound/main/install.sh | COSTHOUND_VERSION=v0.3.0 sh
```

## GitHub Actions

See [GitHub Action](github-action.md).

## Windows

Download the Windows `.exe` from [Releases](https://github.com/ThePun1sh3R/costhound/releases). In PowerShell, go to the download folder and run the file with `.\` in front of its name. For example, rename it to `costhound.exe` after verification and run `.\costhound.exe`. Put it on your PATH to run `costhound` from any folder.

## Go

```sh
go install github.com/ThePun1sh3R/costhound@latest
```

This builds the open-source 43 AWS checks. The release binary runs every check, free, on AWS, Azure and Google Cloud, and takes a Pro or Team key. Make sure your Go binary directory is on your PATH.

## Verify a manual download

Download the binary (or its `.gz`, then unpack it with `gunzip`) and `SHA256SUMS` from the same [release](https://github.com/ThePun1sh3R/costhound/releases). From the download directory, run the matching command.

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
