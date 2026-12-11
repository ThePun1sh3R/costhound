#!/bin/sh
# Install costhound from GitHub Releases (Linux, macOS, AWS CloudShell).
# Usage: curl -fsSL https://raw.githubusercontent.com/ThePun1sh3R/costhound/main/install.sh | sh
# Pin:  COSTHOUND_VERSION=v0.3.0 … | sh
# Dir:  COSTHOUND_INSTALL_DIR=~/.local/bin (default)
set -eu

RELEASES_PAGE='https://github.com/ThePun1sh3R/costhound/releases'
LATEST_URL='https://github.com/ThePun1sh3R/costhound/releases/latest'
DOWNLOAD_BASE='https://github.com/ThePun1sh3R/costhound/releases/download'

download_to() {
	# $1 = url, $2 = dest path
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL "$1" -o "$2"
	elif command -v wget >/dev/null 2>&1; then
		wget -qO "$2" "$1"
	else
		echo "need curl or wget" >&2
		exit 1
	fi
}

# Resolve latest tag via /releases/latest redirect (no GitHub API).
# Prints tag to stdout; returns non-zero on failure (never a bare curl/wget abort).
resolve_latest_tag() {
	_url=
	if command -v curl >/dev/null 2>&1; then
		_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$LATEST_URL") || return 1
	elif command -v wget >/dev/null 2>&1; then
		# 302 to .../releases/tag/vX.Y.Z; do not follow so Location is visible.
		_url=$(wget --max-redirect=0 --server-response --spider "$LATEST_URL" 2>&1 \
			| sed -n 's/^  [Ll]ocation: *//p' | tail -n 1 | tr -d '\r') || true
		[ -n "$_url" ] || return 1
	else
		echo "need curl or wget" >&2
		return 1
	fi
	_tag=$(printf '%s\n' "$_url" | sed -n 's|.*/releases/tag/\([^/?#]*\).*|\1|p')
	[ -n "$_tag" ] || return 1
	printf '%s\n' "$_tag"
}

download_failed() {
	# $1 = url that failed
	echo "download failed: $1" >&2
	echo "see ${RELEASES_PAGE}" >&2
	case "${tag}" in
		v*) ;;
		*)
			echo "hint: version tags usually start with v (try COSTHOUND_VERSION=v${tag})" >&2
			;;
	esac
	exit 1
}

# Print the SHA256SUMS line of one file name ($1), or nothing.
sums_line() {
	awk -v a="$1" '$2 == a || $2 == "*" a' "$tmpdir/SHA256SUMS" | head -n 1
}

# Check a downloaded file ($1, in $tmpdir) against its SHA256SUMS line only
# (other platform rows are ignored). Exits when the line is missing or wrong.
verify_sum() {
	_line=$(sums_line "$1")
	if [ -z "$_line" ]; then
		echo "SHA256SUMS has no line for $1; refusing to install" >&2
		exit 1
	fi
	# The tools are called by name, not from a variable: zsh doesn't split a
	# variable into words, and this script is also piped to zsh.
	if command -v sha256sum >/dev/null 2>&1; then
		(cd "$tmpdir" && printf '%s\n' "$_line" | sha256sum -c -) && return 0
	elif command -v shasum >/dev/null 2>&1; then
		(cd "$tmpdir" && printf '%s\n' "$_line" | shasum -a 256 -c -) && return 0
	else
		echo "need sha256sum or shasum to verify the download" >&2
		exit 1
	fi
	echo "checksum mismatch for $1; refusing to install" >&2
	exit 1
}

main() {
	uname_s=$(uname -s | tr '[:upper:]' '[:lower:]')
	case "$uname_s" in
		linux*) os=linux ;;
		darwin*) os=darwin ;;
		mingw*|msys*|cygwin*)
			echo "Windows isn't supported by this installer." >&2
			echo "Download a release from ${RELEASES_PAGE}" >&2
			exit 1
			;;
		*)
			echo "Unsupported OS (${uname_s}). See ${RELEASES_PAGE}" >&2
			exit 1
			;;
	esac

	uname_m=$(uname -m)
	case "$uname_m" in
		x86_64|amd64) arch=amd64 ;;
		aarch64|arm64) arch=arm64 ;;
		*)
			echo "Unsupported architecture (${uname_m}). See ${RELEASES_PAGE}" >&2
			exit 1
			;;
	esac

	if [ -n "${COSTHOUND_VERSION:-}" ]; then
		tag=$COSTHOUND_VERSION
	else
		if ! tag=$(resolve_latest_tag); then
			echo "could not find the latest version: set COSTHOUND_VERSION=vX.Y.Z" >&2
			echo "see ${RELEASES_PAGE}" >&2
			exit 1
		fi
	fi

	asset="costhound_${tag}_${os}_${arch}"
	dest=${COSTHOUND_INSTALL_DIR:-$HOME/.local/bin}
	asset_url="${DOWNLOAD_BASE}/${tag}/${asset}"
	sums_url="${DOWNLOAD_BASE}/${tag}/SHA256SUMS"

	tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/costhound.XXXXXX")
	trap 'rm -rf "$tmpdir"' EXIT INT TERM HUP

	download_to "$sums_url" "$tmpdir/SHA256SUMS" || download_failed "$sums_url"

	# Newer releases also ship ${asset}.gz, a much smaller download. Take it
	# when this release lists it and gunzip is here; a release without it (an
	# older pinned version), a failed .gz download, or a .gz that matched its
	# checksum but that gunzip can't unpack, falls back to the plain binary
	# (the plain download replaces whatever a failed unpack left behind).
	# A .gz that doesn't match its checksum stops the install.
	got=
	if command -v gunzip >/dev/null 2>&1 && [ -n "$(sums_line "${asset}.gz")" ]; then
		if download_to "${asset_url}.gz" "$tmpdir/${asset}.gz" 2>/dev/null; then
			verify_sum "${asset}.gz"
			if gunzip -c "$tmpdir/${asset}.gz" > "$tmpdir/$asset"; then
				got=gz
			else
				echo "could not unpack ${asset}.gz; downloading the plain binary instead" >&2
			fi
		else
			rm -f "$tmpdir/${asset}.gz"
		fi
	fi
	if [ -z "$got" ]; then
		download_to "$asset_url" "$tmpdir/$asset" || download_failed "$asset_url"
	fi
	# The binary itself is checked either way: downloaded plain or unpacked.
	verify_sum "$asset"

	mkdir -p "$dest"
	# Prefer install(1); fall back to cp + chmod for minimal environments.
	if command -v install >/dev/null 2>&1; then
		install -m 755 "$tmpdir/$asset" "$dest/costhound"
	else
		cp "$tmpdir/$asset" "$dest/costhound"
		chmod 755 "$dest/costhound"
	fi

	echo "installed ${dest}/costhound"
	case ":${PATH}:" in
		*":${dest}:"*) ;;
		*)
			echo "${dest} is not on your PATH; add it, for example:"
			echo "  export PATH=\"${dest}:\$PATH\""
			;;
	esac
	"$dest/costhound" -version
}

main "$@"
