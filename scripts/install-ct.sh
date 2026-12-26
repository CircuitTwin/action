#!/bin/sh
# Install a verified `ct` CLI on Linux, macOS, or Windows (Git Bash) and put it on PATH.
#
# Environment:
#   CT_PATH                  Use this already-built ct binary instead of downloading one.
#   CT_RELEASE               Official release id from CT_DOWNLOAD_BASE (e.g. 0.1.0-8dd594106316).
#                            When CT_PATH and CT_URL are both empty, downloads from CT_DOWNLOAD_BASE
#                            using CT_RELEASE (or latest/manifest.json when empty) and checks the
#                            archive SHA-256 against the release manifest.
#   CT_DOWNLOAD_BASE         Base URL of the official ct downloads container
#                            (default: https://circuittwindownloads.blob.core.windows.net/cli).
#   CT_URL                   https URL of a pinned ct archive (.tar.gz / .zip) or binary.
#                            Overrides the official downloads manifest.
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

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$1" | awk '{print $NF}'
  else
    fail "sha256sum, shasum or openssl is required to verify checksums"
  fi
}

check_sha256() {
  expected=$(printf '%s' "$1" | tr 'A-F' 'a-f')
  target_file="$2"
  actual=$(sha256_file "$target_file" | tr 'A-F' 'a-f')
  [ "$actual" = "$expected" ]
}

os_raw=$(uname -s 2>/dev/null || echo unknown)
arch_raw=$(uname -m 2>/dev/null || echo unknown)
is_windows=0
case "$os_raw" in
  Linux)
    host_os=linux
    if ldd --version 2>&1 | grep -qi musl; then
      fail "this Linux uses musl libc; official ct builds require glibc 2.17 or newer (or pass ct-path)"
    fi
    case "$arch_raw" in
      x86_64 | amd64) target=x86_64-unknown-linux-gnu ;;
      aarch64 | arm64) target=aarch64-unknown-linux-gnu ;;
      *) fail "no official Linux ct build for architecture '$arch_raw' (set ct-url or ct-path)" ;;
    esac
    ;;
  Darwin)
    host_os=darwin
    if [ "$arch_raw" = x86_64 ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = 1 ]; then
      arch_raw=arm64
    fi
    macos=$(sw_vers -productVersion 2>/dev/null || echo 0)
    if [ "${macos%%.*}" -lt 13 ] 2>/dev/null; then
      fail "official macOS ct builds require macOS 13 or newer (found $macos)"
    fi
    case "$arch_raw" in
      arm64 | aarch64) target=aarch64-apple-darwin ;;
      x86_64) target=x86_64-apple-darwin ;;
      *) fail "no official macOS ct build for architecture '$arch_raw' (set ct-url or ct-path)" ;;
    esac
    ;;
  MINGW* | MSYS* | CYGWIN*)
    host_os=windows
    is_windows=1
    case "$arch_raw" in
      x86_64 | amd64) target=x86_64-pc-windows-msvc ;;
      *) fail "no official Windows ct build for architecture '$arch_raw' (set ct-url or ct-path)" ;;
    esac
    ;;
  *)
    fail "unsupported operating system '$os_raw' (set ct-path)"
    ;;
esac

dir="${CT_INSTALL_DIR:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/circuittwin-ct}"
if [ "$is_windows" = 1 ] && command -v cygpath >/dev/null 2>&1; then
  dir=$(cygpath -u "$dir")
fi
work="$dir/download"
mkdir -p "$work"

if [ "$is_windows" = 1 ]; then
  bin_name='ct.exe'
else
  bin_name='ct'
fi
installed_bin="$dir/$bin_name"

if [ -n "${CT_PATH:-}" ]; then
  [ -f "$CT_PATH" ] || fail "ct-path does not name a file"
  cp -- "$CT_PATH" "$installed_bin"
  if [ -n "${CT_SHA256:-}" ]; then
    check_sha256 "$CT_SHA256" "$installed_bin" || fail "ct-path does not have the pinned SHA-256"
  fi
else
  proto='=https'
  if [ "${CT_ALLOW_INSECURE_HTTP:-false}" = "true" ]; then proto='=https,http'; fi
  fetch() {
    fetch_dir=$(dirname "$2")
    fetch_name=$(basename "$2")
    (
      cd "$fetch_dir" && curl --fail --silent --show-error --location --proto "$proto" --proto-redir "$proto" \
        --connect-timeout 10 --max-time 300 --retry 2 -o "$fetch_name" "$1"
    )
  }
  ensure_cosign() {
    if [ -n "${COSIGN_BIN:-}" ] && [ -x "$COSIGN_BIN" ]; then return 0; fi
    if command -v cosign >/dev/null 2>&1; then
      COSIGN_BIN=$(command -v cosign)
      printf '%s\n' "$CT_COSIGN_PUBLIC_KEY" >"$work/release.pub"
      return 0
    fi
    if [ "$host_os" != linux ] || [ "$target" != x86_64-unknown-linux-gnu ]; then
      fail "cosign verification on $target requires cosign preinstalled on PATH"
    fi
    # cosign 3.1.3, pinned by digest like the release chain (ADR-0042).
    cosign="$work/cosign"
    fetch https://github.com/sigstore/cosign/releases/download/v3.1.3/cosign-linux-amd64 "$cosign" \
      || fail "could not download cosign"
    check_sha256 4629c757b7618056f8ddd7e2625ae9fdd94c0372a65049520bc7d9df9efc7f71 "$cosign" \
      || fail "the cosign download does not match its pinned digest"
    chmod 0755 "$cosign"
    COSIGN_BIN="$cosign"
    printf '%s\n' "$CT_COSIGN_PUBLIC_KEY" >"$work/release.pub"
  }

  COSIGN_BIN=''
  url="${CT_URL:-}"
  sha256=$(printf '%s' "${CT_SHA256:-}" | tr 'A-F' 'a-f')
  manifest_signer=''
  if [ -z "$url" ]; then
    base="${CT_DOWNLOAD_BASE:-$DEFAULT_DOWNLOAD_BASE}"
    base="${base%/}"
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
      "$COSIGN_BIN" verify-blob --key "$work/release.pub" --bundle "$work/manifest.sigstore.json" "$work/manifest.json" >/dev/null 2>&1 \
        || fail "the cosign signature of manifest.json is not valid for the given public key"
    fi
    grep -q '"schema": "ct.cli-release/1"' "$work/manifest.json" || fail "the release manifest is not a ct.cli-release/1 manifest"
    release=$(sed -n 's/^  "release": "\([0-9A-Za-z.-]*\)",$/\1/p' "$work/manifest.json")
    [ -n "$release" ] || fail "the release manifest names no release"
    manifest_artifacts() {
      tr -d '\r\n' < "$1" | awk '{
        depth = 0; buf = ""
        for (i = 1; i <= length($0); i++) {
          c = substr($0, i, 1)
          if (c == "{") { depth++; if (depth == 2) buf = "" }
          if (depth >= 2) buf = buf c
          if (c == "}") { if (depth == 2) print buf; depth-- }
        }
      }'
    }
    line=$(manifest_artifacts "$work/manifest.json" | grep "\"target\": \"$target\"" | head -n 1 || true)
    # The unsigned ct.exe is built on Linux and listed as windows-gnu; a signed package is windows-msvc.
    if [ -z "$line" ] && [ "$target" = x86_64-pc-windows-msvc ]; then
      line=$(manifest_artifacts "$work/manifest.json" | grep '"target": "x86_64-pc-windows-gnu"' | head -n 1 || true)
      [ -z "$line" ] || target=x86_64-pc-windows-gnu
    fi
    [ -n "$line" ] || fail "release $release has no build for $target"
    manifest_file=$(printf '%s\n' "$line" | sed -n 's/.*"file": "\([^"]*\)".*/\1/p')
    manifest_sha=$(printf '%s\n' "$line" | sed -n 's/.*"sha256": "\([^"]*\)".*/\1/p')
    manifest_signer=$(printf '%s\n' "$line" | sed -n 's/.*"signerSha256": "\([0-9a-f]*\)".*/\1/p')
    case "$manifest_file" in
      ct-*.tar.gz | ct-*.zip) ;;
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
  check_sha256 "$sha256" "$file" || fail "the download does not match ct-sha256; refusing to run it"
  if [ -n "${CT_COSIGN_PUBLIC_KEY:-}" ]; then
    ensure_cosign
    fetch "${CT_SIGNATURE_URL:-$url.sigstore.json}" "$work/bundle.sigstore.json" \
      || fail "could not download the signature bundle"
    "$COSIGN_BIN" verify-blob --key "$work/release.pub" --bundle "$work/bundle.sigstore.json" "$file" >/dev/null 2>&1 \
      || fail "the cosign signature of the ct download is not valid for the given public key"
  fi

  mkdir -p "$work/extract"
  if [ "$is_windows" = 1 ]; then
    extracted=0
    if command -v unzip >/dev/null 2>&1 && unzip -q -o "$file" -d "$work/extract" >/dev/null 2>&1; then
      extracted=1
    elif command -v powershell.exe >/dev/null 2>&1; then
      cp -- "$file" "$work/archive.zip"
      win_zip=$(cygpath -w "$work/archive.zip" 2>/dev/null || printf '%s' "$work/archive.zip")
      win_dest=$(cygpath -w "$work/extract" 2>/dev/null || printf '%s' "$work/extract")
      CT_WIN_ZIP="$win_zip" CT_WIN_DEST="$win_dest" powershell.exe -NoProfile -NonInteractive -Command \
        'Expand-Archive -LiteralPath $env:CT_WIN_ZIP -DestinationPath $env:CT_WIN_DEST -Force' >/dev/null 2>&1 && extracted=1 || true
    elif tar -xf "$file" -C "$work/extract" >/dev/null 2>&1; then
      extracted=1
    fi
    if [ "$extracted" = 1 ]; then
      found=$(find "$work/extract" -type f -name ct.exe | head -n 1 || true)
      [ -n "$found" ] || fail "the Windows archive holds no file named ct.exe"
      found_dir=$(dirname "$found")
      cp -- "$found" "$installed_bin"
      # Copy companion executables / DLLs packaged alongside ct.exe (for example ct-occt-mesh.exe).
      for companion in "$found_dir"/*.exe "$found_dir"/*.dll; do
        [ -f "$companion" ] || continue
        cname=$(basename "$companion")
        [ "$cname" = "ct.exe" ] && continue
        cp -- "$companion" "$dir/$cname"
        chmod 0755 "$dir/$cname" 2>/dev/null || true
      done
    else
      cp -- "$file" "$installed_bin"
    fi
    if [ -n "$manifest_signer" ] && command -v powershell.exe >/dev/null 2>&1; then
      win_exe=$(cygpath -w "$installed_bin" 2>/dev/null || printf '%s' "$installed_bin")
      actual_signer=$(CT_WIN_EXE="$win_exe" powershell.exe -NoProfile -NonInteractive -Command \
        '$s = Get-AuthenticodeSignature -LiteralPath $env:CT_WIN_EXE; if ($s.Status -ne "Valid" -or $null -eq $s.SignerCertificate) { exit 1 }; $h = [Security.Cryptography.SHA256]::Create(); ([BitConverter]::ToString($h.ComputeHash($s.SignerCertificate.RawData)) -replace "-", "").ToLowerInvariant()' \
        2>/dev/null | tr -d '\r' || true)
      [ "$actual_signer" = "$manifest_signer" ] \
        || fail "ct.exe Authenticode signer ($actual_signer) does not match manifest signer ($manifest_signer)"
    fi
  elif tar -tzf "$file" >/dev/null 2>&1; then
    # Take ct plus any companion executables alongside it (for example ct-occt-mesh).
    tar -xzf "$file" -C "$work/extract" --no-same-owner 2>/dev/null || tar -xzf "$file" -C "$work/extract"
    found=$(find "$work/extract" -type f -name ct | head -n 1)
    [ -n "$found" ] || fail "the archive holds no file named ct"
    found_dir=$(dirname "$found")
    cp -- "$found" "$installed_bin"
    for companion in "$found_dir"/ct-*; do
      [ -f "$companion" ] || continue
      cname=$(basename "$companion")
      [ "$cname" = "ct" ] && continue
      cp -- "$companion" "$dir/$cname"
      chmod 0755 "$dir/$cname" 2>/dev/null || true
    done
  else
    cp -- "$file" "$installed_bin"
  fi
fi

chmod 0755 "$installed_bin"
if [ "$is_windows" = 1 ] && [ ! -e "$dir/ct" ]; then
  cat >"$dir/ct" <<'SHIM'
#!/bin/sh
exec "$(dirname "$0")/ct.exe" "$@"
SHIM
  chmod 0755 "$dir/ct"
fi
rm -rf "$work"
reported=$("$installed_bin" --version 2>/dev/null) || fail "the installed ct does not run on this machine"
if [ -n "${CT_VERSION:-}" ]; then
  case "$reported" in
    *"$CT_VERSION"*) ;;
    *) fail "ct reports '$reported', not the pinned version $CT_VERSION" ;;
  esac
fi
printf 'circuittwin: installed %s (%s)\n' "$reported" "$target"
PATH="$dir:$PATH"
export PATH
if [ -n "${GITHUB_PATH:-}" ]; then
  if [ "$is_windows" = 1 ] && command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$dir" >>"$GITHUB_PATH"
  else
    printf '%s\n' "$dir" >>"$GITHUB_PATH"
  fi
fi
if [ -n "${GITHUB_ENV:-}" ]; then
  printf 'CT_BIN=%s\n' "$installed_bin" >>"$GITHUB_ENV"
fi
