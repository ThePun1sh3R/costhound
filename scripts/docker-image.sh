#!/usr/bin/env bash
# Build the costhound container image for one release from its Linux binaries
# (amd64 and arm64), checked against SHA256SUMS first. Plain `docker build`
# per architecture plus `docker manifest`, so it needs no buildx and no
# emulation (the Dockerfile only copies the binary).
#
# Usage: scripts/docker-image.sh vX.Y.Z           build and test locally
#        scripts/docker-image.sh vX.Y.Z --push    also push :vX.Y.Z and :latest
# Env:   COSTHOUND_DIST  folder with the binaries + SHA256SUMS (default: dist)
#        COSTHOUND_IMAGE image name (default: ghcr.io/thepun1sh3r/costhound)
# Pushing needs `docker login ghcr.io` with a token that can write packages.
set -euo pipefail
cd "$(dirname "$0")/.."

tag=${1:?usage: $0 vX.Y.Z [--push]}
push=${2:-}
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "version must look like v1.2.3" >&2; exit 1; }
[ -z "$push" ] || [ "$push" = --push ] || { echo "the only option is --push" >&2; exit 1; }
dist=${COSTHOUND_DIST:-dist}
image=${COSTHOUND_IMAGE:-ghcr.io/thepun1sh3r/costhound}

ctx=$(mktemp -d)
trap 'rm -rf "$ctx"' EXIT
native=$(docker version --format '{{.Server.Arch}}')
# The base index pinned in the Dockerfile, and one image digest per
# architecture from it (the classic image store keeps one platform per
# reference, so each build pulls its own architecture's digest).
index=$(sed -n 's/^ARG BASE=//p' deploy/docker/Dockerfile)
repo=${index%@*}; repo=${repo%:*}

for arch in amd64 arm64; do
  asset="costhound_${tag}_linux_${arch}"
  want=$(awk -v a="$asset" '$2 == a || $2 == "*" a { print $1 }' "$dist/SHA256SUMS")
  got=$(sha256sum "$dist/$asset" | awk '{print $1}')
  [ -n "$want" ] && [ "$got" = "$want" ] || { echo "$dist/$asset doesn't match SHA256SUMS" >&2; exit 1; }

  rm -rf "${ctx:?}/$arch"; mkdir -p "$ctx/$arch"
  install -m 755 "$dist/$asset" "$ctx/$arch/costhound"
  cp deploy/docker/Dockerfile "$ctx/$arch/Dockerfile"
  base=$(docker manifest inspect "$index" | jq -r --arg a "$arch" \
    '.manifests[] | select(.platform.os == "linux" and .platform.architecture == $a) | .digest')
  [[ "$base" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "no linux/$arch image in $index" >&2; exit 1; }
  docker build -q --platform "linux/$arch" --build-arg "BASE=$repo@$base" --build-arg "VERSION=$tag" \
    -t "$image:$tag-$arch" "$ctx/$arch"

  built=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image:$tag-$arch")
  [ "$built" = "linux/$arch" ] || { echo "$image:$tag-$arch is $built, not linux/$arch" >&2; exit 1; }
  if [ "$arch" = "$native" ]; then
    out=$(docker run --rm "$image:$tag-$arch" -version)
    case "$out" in "costhound $tag"*) echo "ok $image:$tag-$arch: $out" ;; *) echo "unexpected -version: $out" >&2; exit 1 ;; esac
  else
    echo "ok $image:$tag-$arch (built; not run on this $native machine)"
  fi
done

[ "$push" = --push ] || { echo "built locally; add --push to publish"; exit 0; }

for arch in amd64 arm64; do docker push -q "$image:$tag-$arch"; done
for t in "$tag" latest; do
  docker manifest rm "$image:$t" >/dev/null 2>&1 || true
  docker manifest create "$image:$t" "$image:$tag-amd64" "$image:$tag-arm64"
  docker manifest push "$image:$t"
done
echo "pushed $image:$tag and :latest (amd64 + arm64)"
