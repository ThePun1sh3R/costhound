#!/usr/bin/env bash
# GitHub Action step 1: download the costhound release binary for this
# runner and check it against the release's SHA256SUMS before use.
# Inputs (env): INPUT_VERSION, ACTION_REF. Output: bin=<path to costhound>.
set -euo pipefail

REPO_URL=https://github.com/ThePun1sh3R/costhound
semver='^v[0-9]+\.[0-9]+\.[0-9]+$'

tag=${INPUT_VERSION:-}
if [ -z "$tag" ] && [[ "${ACTION_REF:-}" =~ $semver ]]; then
  tag=$ACTION_REF   # pinned action => the same costhound release
fi
if [ -z "$tag" ] || [ "$tag" = latest ]; then
  url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$REPO_URL/releases/latest")
  tag=${url##*/releases/tag/}
fi
if ! [[ "$tag" =~ $semver ]]; then
  echo "::error::costhound version must look like v1.2.3 (got '$tag')"
  exit 1
fi

case "${RUNNER_OS:-}" in
  Linux) os=linux ;;
  macOS) os=darwin ;;
  Windows) os=windows ;;
  *) echo "::error::unsupported runner OS '${RUNNER_OS:-}'"; exit 1 ;;
esac
case "${RUNNER_ARCH:-}" in
  X64) arch=amd64 ;;
  ARM64) arch=arm64 ;;
  *) echo "::error::unsupported runner architecture '${RUNNER_ARCH:-}'"; exit 1 ;;
esac
ext=; [ "$os" = windows ] && ext=.exe
asset="costhound_${tag}_${os}_${arch}${ext}"
if [ "$os" = windows ] && [ "$arch" != amd64 ]; then
  echo "::error::costhound has no $asset build"; exit 1
fi

dir="${RUNNER_TEMP:-/tmp}/costhound-$tag"
mkdir -p "$dir"
curl -fsSL --retry 3 -o "$dir/$asset" "$REPO_URL/releases/download/$tag/$asset"
curl -fsSL --retry 3 -o "$dir/SHA256SUMS" "$REPO_URL/releases/download/$tag/SHA256SUMS"

want=$(awk -v a="$asset" '$2 == a || $2 == "*" a { print $1 }' "$dir/SHA256SUMS")
if [ -z "$want" ]; then
  echo "::error::SHA256SUMS of $tag has no line for $asset"; exit 1
fi
# Hash from stdin: on Windows runners RUNNER_TEMP is a backslash path, and
# sha256sum/shasum put a "\" before the hash when the file name has one.
if command -v sha256sum >/dev/null 2>&1; then
  got=$(sha256sum < "$dir/$asset" | awk '{print $1}')
else
  got=$(shasum -a 256 < "$dir/$asset" | awk '{print $1}')
fi
if [ "$got" != "$want" ]; then
  echo "::error::checksum mismatch for $asset (want $want, got $got)"; exit 1
fi

bin="$dir/costhound$ext"
mv "$dir/$asset" "$bin"
chmod 755 "$bin"
"$bin" -version
echo "bin=$bin" >> "$GITHUB_OUTPUT"
