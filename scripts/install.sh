#!/bin/sh
set -eu

# One-line bootstrapper for NoLive prebuilt macOS releases:
#   curl -fsSL https://github.com/syscl/NoLive/releases/latest/download/install.sh | sh
#
# Verifies install-macos.sh against SHA256SUMS before running it.

NOLIVE_REPO="${NOLIVE_REPO:-syscl/NoLive}"
# Stamped by `.github/workflows/release.yml` when uploaded as a release asset.
DEFAULT_RELEASE_TAG=""
RELEASE_TAG="${NOLIVE_RELEASE_TAG:-$DEFAULT_RELEASE_TAG}"

OS="$(uname -s)"
ARCH="$(uname -m)"

if [ "$OS" != "Darwin" ]; then
  echo "error: NoLive is macOS 27.3+ only (detected '$OS')" >&2
  exit 1
fi

if [ "$ARCH" != "arm64" ]; then
  echo "error: NoLive requires Apple Silicon (arm64); detected '$ARCH'" >&2
  exit 1
fi

if [ "${NOLIVE_SKIP_OS_CHECK:-0}" != "1" ]; then
  MACOS_VER="$(/usr/bin/sw_vers -productVersion 2>/dev/null || echo "0.0")"
  if ! /usr/bin/awk -v v="$MACOS_VER" 'BEGIN {
    split(v, a, ".");
    maj = a[1] + 0; min = a[2] + 0;
    exit (maj > 27 || (maj == 27 && min >= 3)) ? 0 : 1;
  }'; then
    echo "error: NoLive requires macOS 27.3 or later (detected macOS ${MACOS_VER})" >&2
    exit 1
  fi
fi

if [ -z "$RELEASE_TAG" ] || [ "$RELEASE_TAG" = "latest" ]; then
  EFFECTIVE_URL="$(/usr/bin/curl -fsSLI --proto '=https' --tlsv1.2 -o /dev/null -w '%{url_effective}' \
    "https://github.com/${NOLIVE_REPO}/releases/latest")"
  RELEASE_TAG="${EFFECTIVE_URL##*/}"
  if [ -z "$RELEASE_TAG" ] || [ "$RELEASE_TAG" = "latest" ] || [ "$RELEASE_TAG" = "releases" ]; then
    echo "error: could not resolve latest release for ${NOLIVE_REPO}; set NOLIVE_RELEASE_TAG=vYY.M.MICRO" >&2
    exit 1
  fi
fi

TMPDIR_BOOT="$(/usr/bin/mktemp -d /tmp/nolive-bootstrap.XXXXXX)"
chmod 0700 "$TMPDIR_BOOT"
trap 'rm -rf "$TMPDIR_BOOT"' EXIT

BASE_URL="https://github.com/${NOLIVE_REPO}/releases/download/${RELEASE_TAG}"
SUMS_FILE="${TMPDIR_BOOT}/SHA256SUMS"
INSTALLER_FILE="${TMPDIR_BOOT}/install-macos.sh"

echo "==> Fetching verified NoLive ${RELEASE_TAG} macOS installer..."
/usr/bin/curl -fsSL --proto '=https' --tlsv1.2 "${BASE_URL}/SHA256SUMS" -o "$SUMS_FILE"
/usr/bin/curl -fsSL --proto '=https' --tlsv1.2 "${BASE_URL}/install-macos.sh" -o "$INSTALLER_FILE"

EXPECTED_SHA="$(/usr/bin/awk '{ sub(/^\*/, "", $2); if ($2 == "install-macos.sh") { print $1; exit } }' "$SUMS_FILE")"
if ! printf '%s\n' "$EXPECTED_SHA" | /usr/bin/grep -Eq '^[0-9a-fA-F]{64}$'; then
  echo "error: valid SHA-256 entry for install-macos.sh not found in SHA256SUMS (${RELEASE_TAG})" >&2
  exit 1
fi

ACTUAL_SHA="$(/usr/bin/shasum -a 256 "$INSTALLER_FILE" | /usr/bin/awk '{print $1}')"
if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
  echo "error: SHA-256 mismatch for install-macos.sh!" >&2
  echo "  expected: ${EXPECTED_SHA}" >&2
  echo "  actual  : ${ACTUAL_SHA}" >&2
  exit 1
fi

chmod 0700 "$INSTALLER_FILE"
NOLIVE_REPO="$NOLIVE_REPO" NOLIVE_RELEASE_TAG="$RELEASE_TAG" \
  /bin/bash "$INSTALLER_FILE" install
