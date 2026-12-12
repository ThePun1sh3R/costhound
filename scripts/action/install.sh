#!/usr/bin/env bash
# GitHub Action step 1: download the costhound release binary for this
# runner (its .gz when the release has one) and check it against the
# release's SHA256SUMS before use.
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
base="$REPO_URL/releases/download/$tag"
curl -fsSL --retry 3 -o "$dir/SHA256SUMS" "$base/SHA256SUMS"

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
# Print the SHA256SUMS checksum of one file name ($1), or nothing.
sum_of() {
  awk -v a="$1" '$2 == a || $2 == "*" a { print $1; exit }' "$dir/SHA256SUMS"
}

# Check a downloaded file ($1, in $dir) against its own SHA256SUMS line.
# A missing line or a mismatch stops the step.
verify_sum() {
  local want got
  want=$(sum_of "$1")
  if [ -z "$want" ]; then
    echo "::error::SHA256SUMS of $tag has no line for $1"; exit 1
  fi
  # The file is hashed from stdin: given a name with a backslash (RUNNER_TEMP
  # on a Windows runner), both tools put a "\" before the checksum.
  if command -v sha256sum >/dev/null 2>&1; then
    got=$(sha256sum < "$dir/$1" | awk '{print $1}')
  else
    got=$(shasum -a 256 < "$dir/$1" | awk '{print $1}')
  fi
  if [ "$got" != "$want" ]; then
    echo "::error::checksum mismatch for $1 (want $want, got $got)"; exit 1
  fi
}

# Newer releases also ship $asset.gz, a much smaller download. Take it when
# this release lists it and gunzip is here; a release without it (an older
# pinned version), a failed .gz download, or a .gz that matched its checksum
# but that gunzip can't unpack, falls back to the plain binary (the plain
# download replaces whatever a failed unpack left behind). A .gz that doesn't
# match its checksum stops the step.
got_gz=
if command -v gunzip >/dev/null 2>&1 && [ -n "$(sum_of "$asset.gz")" ]; then
  if curl -fsSL --retry 3 -o "$dir/$asset.gz" "$base/$asset.gz" 2>/dev/null; then
    verify_sum "$asset.gz"
    if gunzip -c "$dir/$asset.gz" > "$dir/$asset"; then
      got_gz=1
    else
      echo "::warning::could not unpack $asset.gz; downloading the plain binary instead"
    fi
  fi
  rm -f "$dir/$asset.gz"
fi
if [ -z "$got_gz" ]; then
  curl -fsSL --retry 3 -o "$dir/$asset" "$base/$asset"
fi
# The binary itself is checked either way: downloaded plain or unpacked.
verify_sum "$asset"

bin="$dir/costhound$ext"
mv "$dir/$asset" "$bin"
chmod 755 "$bin"
"$bin" -version
echo "bin=$bin" >> "$GITHUB_OUTPUT"
