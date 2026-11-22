#!/bin/sh
# Install a verified `ct` CLI and put it on PATH.
#
# Environment:
#   CT_PATH                  Use this already-built ct instead of downloading one.
#   CT_RELEASE               Official release id from CT_DOWNLOAD_BASE (e.g. 0.1.0-287d49a4a6b9).
#                            When CT_PATH and CT_URL are both empty, downloads from CT_DOWNLOAD_BASE
#                            using CT_RELEASE (or latest/manifest.json when empty) and checks the
#                            archive SHA-256 against the release manifest.
#   CT_DOWNLOAD_BASE         Base URL of the official ct downloads container
#                            (default: https://circuittwindownloads.blob.core.windows.net/cli).
#   CT_URL                   https URL of a pinned ct Linux archive (.tar.gz holding `ct`) or binary.
#   CT_SHA256                SHA-256 (64 hex digits) the download must have. Required with CT_URL;
#                            optional with CT_RELEASE / latest (enforced if set).
#   CT_VERSION               Version `ct --version` must report. Optional but recommended.
#   CT_COSIGN_PUBLIC_KEY     Release public key (PEM text). When set, the download (and manifest,
#                            in manifest mode) must also verify with cosign.
#   CT_SIGNATURE_URL         Sigstore bundle of the download (default: CT_URL + .sigstore.json).
#   CT_ALLOW_INSECURE_HTTP   "true" permits an http URL (a mirror on a private network); the checksum still applies.
#   CT_INSTALL_DIR           Where ct is installed (default: a temporary directory).
#
# Exit codes: 0 installed, 2 invalid input or a failed check.
set -eu

DEFAULT_DOWNLOAD_BASE='https://circuittwindownloads.blob.core.windows.net/cli'

fail() {
  printf 'circuittwin: %s\n' "$*" >&2
  exit 2
}

dir="${CT_INSTALL_DIR:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/circuittwin-ct}"
work="$dir/download"
mkdir -p "$work"

if [ -n "${CT_PATH:-}" ]; then
  [ -f "$CT_PATH" ] || fail "ct-path does not name a file"
  cp -- "$CT_PATH" "$dir/ct"
  if [ -n "${CT_SHA256:-}" ]; then
    printf '%s  %s\n' "$CT_SHA256" "$dir/ct" | sha256sum -c - >/dev/null 2>&1 \
      || fail "ct-path does not have the pinned SHA-256"
  fi
else
  proto='=https'
  if [ "${CT_ALLOW_INSECURE_HTTP:-false}" = "true" ]; then proto='=https,http'; fi
  fetch() {
    curl --fail --silent --show-error --location --proto "$proto" --proto-redir "$proto" \
      --connect-timeout 10 --max-time 300 --retry 2 -o "$2" "$1"
  }
  ensure_cosign() {
    if [ -x "$work/cosign" ]; then return 0; fi
    # cosign 3.1.3, pinned by digest like the release chain (ADR-0042).
    cosign="$work/cosign"
    fetch https://github.com/sigstore/cosign/releases/download/v3.1.3/cosign-linux-amd64 "$cosign" \
      || fail "could not download cosign"
    printf '%s  %s\n' 4629c757b7618056f8ddd7e2625ae9fdd94c0372a65049520bc7d9df9efc7f71 "$cosign" \
      | sha256sum -c - >/dev/null 2>&1 || fail "the cosign download does not match its pinned digest"
    chmod 0755 "$cosign"
    printf '%s\n' "$CT_COSIGN_PUBLIC_KEY" >"$work/release.pub"
  }

  url="${CT_URL:-}"
  sha256="${CT_SHA256:-}"
  if [ -z "$url" ]; then
    base="${CT_DOWNLOAD_BASE:-$DEFAULT_DOWNLOAD_BASE}"
    base="${base%/}"
    arch=$(uname -m)
    case "$arch" in
      x86_64 | amd64) target=x86_64-unknown-linux-gnu ;;
      aarch64 | arm64) target=aarch64-unknown-linux-gnu ;;
      *) fail "no official Linux ct build for architecture '$arch' (set ct-url or ct-path)" ;;
    esac
    if [ -n "${CT_RELEASE:-}" ]; then
      case "$CT_RELEASE" in
        *[!0-9A-Za-z.-]*) fail "ct-release is not a valid release id ($CT_RELEASE)" ;;
      esac
      manifest_url="$base/releases/$CT_RELEASE/manifest.json"
    else
      manifest_url="$base/latest/manifest.json"
    fi
    fetch "$manifest_url" "$work/manifest.json" || fail "could not download the ct release manifest ($manifest_url)"
    if [ -n "${CT_COSIGN_PUBLIC_KEY:-}" ]; then
      ensure_cosign
      fetch "$manifest_url.sigstore.json" "$work/manifest.sigstore.json" \
        || fail "could not download the manifest signature bundle"
      "$work/cosign" verify-blob --key "$work/release.pub" --bundle "$work/manifest.sigstore.json" "$work/manifest.json" >/dev/null 2>&1 \
        || fail "the cosign signature of manifest.json is not valid for the given public key"
    fi
    grep -q '"schema": "ct.cli-release/1"' "$work/manifest.json" || fail "the release manifest is not a ct.cli-release/1 manifest"
    release=$(sed -n 's/^  "release": "\([0-9A-Za-z.-]*\)",$/\1/p' "$work/manifest.json")
    [ -n "$release" ] || fail "the release manifest names no release"
    line=$(grep "\"target\": \"$target\"" "$work/manifest.json" | head -n 1 || true)
    [ -n "$line" ] || fail "release $release has no build for $target"
    manifest_file=$(printf '%s\n' "$line" | sed -n 's/.*"file": "\([^"]*\)".*/\1/p')
    manifest_sha=$(printf '%s\n' "$line" | sed -n 's/.*"sha256": "\([^"]*\)".*/\1/p')
    case "$manifest_file" in
      ct-*.tar.gz) ;;
      *) fail "the release manifest names an unexpected file for $target" ;;
    esac
    case "$manifest_file" in
      */* | *..*) fail "the release manifest names an unexpected file for $target" ;;
    esac
    if [ -n "$sha256" ] && [ "$sha256" != "$manifest_sha" ]; then
      fail "release $release manifest SHA-256 ($manifest_sha) does not match pinned ct-sha256"
    fi
    url="$base/releases/$release/$manifest_file"
    sha256="$manifest_sha"
  fi

  case "$sha256" in
    *[!0-9a-f]* | '') fail "ct-sha256 must be the 64 lowercase hex digits of the download's SHA-256" ;;
  esac
  [ "${#sha256}" -eq 64 ] || fail "ct-sha256 must be 64 hex digits"
  file="$work/download"
  fetch "$url" "$file" || fail "could not download ct from $url"
  printf '%s  %s\n' "$sha256" "$file" | sha256sum -c - >/dev/null 2>&1 \
    || fail "the download does not match ct-sha256; refusing to run it"
  if [ -n "${CT_COSIGN_PUBLIC_KEY:-}" ]; then
    ensure_cosign
    fetch "${CT_SIGNATURE_URL:-$url.sigstore.json}" "$work/bundle.sigstore.json" \
      || fail "could not download the signature bundle"
    "$work/cosign" verify-blob --key "$work/release.pub" --bundle "$work/bundle.sigstore.json" "$file" >/dev/null 2>&1 \
      || fail "the cosign signature of the ct download is not valid for the given public key"
  fi
  if tar -tzf "$file" >/dev/null 2>&1; then
    # Only the file named ct is taken from the archive.
    mkdir -p "$work/extract"
    tar -xzf "$file" -C "$work/extract" --no-same-owner
    found=$(find "$work/extract" -type f -name ct | head -n 1)
    [ -n "$found" ] || fail "the archive holds no file named ct"
    cp -- "$found" "$dir/ct"
  else
    cp -- "$file" "$dir/ct"
  fi
fi

chmod 0755 "$dir/ct"
rm -rf "$work"
reported=$("$dir/ct" --version 2>/dev/null) || fail "the installed ct does not run on this machine"
if [ -n "${CT_VERSION:-}" ]; then
  case "$reported" in
    *"$CT_VERSION"*) ;;
    *) fail "ct reports '$reported', not the pinned version $CT_VERSION" ;;
  esac
fi
printf 'circuittwin: installed %s\n' "$reported"
PATH="$dir:$PATH"
export PATH
if [ -n "${GITHUB_PATH:-}" ]; then printf '%s\n' "$dir" >>"$GITHUB_PATH"; fi
