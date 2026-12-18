#!/usr/bin/env bash
set -euo pipefail

# macOS installer for NoLive (prebuilt SHA-256-verified release OR local cargo build).
# Compatible with stock macOS /bin/bash (3.2) and requires zero Xcode and zero sudo.

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
NOLIVE_REPO="${NOLIVE_REPO:-syscl/NoLive}"
# Stamped by `.github/workflows/release.yml` on release assets; empty in git checkouts.
DEFAULT_RELEASE_TAG=""
RELEASE_TAG="${NOLIVE_RELEASE_TAG:-$DEFAULT_RELEASE_TAG}"
HOST_ARCH="$(/usr/bin/uname -m)"

if [ -w "/Applications" ] || [ ! -e "/Applications" ]; then
  APP_BUNDLE="/Applications/NoLive.app"
else
  APP_BUNDLE="${HOME}/Applications/NoLive.app"
fi
APP_BIN="${APP_BUNDLE}/Contents/MacOS/nolive"

RELEASE_TMPDIR=""
STAGE_TMPDIR=""
cleanup_tmpdirs() {
  if [ -n "$RELEASE_TMPDIR" ]; then
    rm -rf "$RELEASE_TMPDIR"
  fi
  if [ -n "$STAGE_TMPDIR" ]; then
    rm -rf "$STAGE_TMPDIR"
  fi
}
trap cleanup_tmpdirs EXIT

resolve_cargo() {
  if [ -n "${CARGO:-}" ] && [ -x "$CARGO" ]; then
    echo "$CARGO"
    return 0
  fi
  if command -v cargo >/dev/null 2>&1; then
    command -v cargo
    return 0
  fi
  if [ -x "${HOME}/.cargo/bin/cargo" ]; then
    echo "${HOME}/.cargo/bin/cargo"
    return 0
  fi
  local tc
  for tc in "${HOME}"/.rustup/toolchains/*/bin/cargo; do
    if [ -x "$tc" ]; then
      echo "$tc"
      return 0
    fi
  done
  echo "error: cargo not found; install Rust via https://rustup.rs or pass CARGO=/path/to/cargo" >&2
  exit 1
}

resolve_sign_identity() {
  # Default to ad-hoc signing (`-`) so we never silently use a user's personal
  # or corporate keychain certificate; opt in explicitly via CODESIGN_IDENTITY.
  echo "${CODESIGN_IDENTITY:--}"
}

resolve_release_tag() {
  if [ -n "$RELEASE_TAG" ] && [ "$RELEASE_TAG" != "latest" ]; then
    echo "$RELEASE_TAG"
    return 0
  fi
  local effective_url tag
  effective_url="$(/usr/bin/curl -fsSLI --proto '=https' --tlsv1.2 -o /dev/null -w '%{url_effective}' \
    "https://github.com/${NOLIVE_REPO}/releases/latest")"
  tag="${effective_url##*/}"
  if [ -z "$tag" ] || [ "$tag" = "latest" ] || [ "$tag" = "releases" ]; then
    echo "error: could not resolve latest release tag for ${NOLIVE_REPO}; set NOLIVE_RELEASE_TAG=vYY.M.MICRO" >&2
    exit 1
  fi
  echo "$tag"
}

SRC_BIN=""
SRC_PLIST=""
SRC_ICON=""

fetch_prebuilt_release() {
  local tag archive base_url sums_file archive_file expected_sha actual_sha pkg_dir
  tag="$(resolve_release_tag)"
  archive="nolive-${tag}-macos-${HOST_ARCH}.tar.gz"
  base_url="https://github.com/${NOLIVE_REPO}/releases/download/${tag}"

  RELEASE_TMPDIR="$(/usr/bin/mktemp -d /tmp/nolive-release.XXXXXX)"
  chmod 0700 "$RELEASE_TMPDIR"
  sums_file="${RELEASE_TMPDIR}/SHA256SUMS"
  archive_file="${RELEASE_TMPDIR}/${archive}"

  echo "==> Downloading prebuilt NoLive ${tag} (${HOST_ARCH}) from ${NOLIVE_REPO}..."
  /usr/bin/curl -fsSL --proto '=https' --tlsv1.2 "${base_url}/SHA256SUMS" -o "$sums_file"
  /usr/bin/curl -fsSL --proto '=https' --tlsv1.2 "${base_url}/${archive}" -o "$archive_file"

  expected_sha="$(/usr/bin/awk -v f="$archive" '{ sub(/^\*/, "", $2); if ($2 == f) { print $1; exit } }' "$sums_file")"
  if ! /usr/bin/grep -Eq '^[0-9a-fA-F]{64}$' <<< "$expected_sha"; then
    echo "error: valid SHA-256 entry for ${archive} not found in SHA256SUMS (${tag})" >&2
    exit 1
  fi
  actual_sha="$(/usr/bin/shasum -a 256 "$archive_file" | /usr/bin/awk '{print $1}')"
  if [ "$actual_sha" != "$expected_sha" ]; then
    echo "error: SHA-256 mismatch for ${archive}!" >&2
    echo "  expected: ${expected_sha}" >&2
    echo "  actual  : ${actual_sha}" >&2
    exit 1
  fi
  echo "  [verified SHA-256] ${archive}"

  /usr/bin/tar -xzf "$archive_file" -C "$RELEASE_TMPDIR"
  pkg_dir="${RELEASE_TMPDIR}/nolive-${tag}-macos-${HOST_ARCH}"
  if [ ! -x "${pkg_dir}/bin/nolive" ] || [ ! -f "${pkg_dir}/Info.plist" ]; then
    echo "error: extracted archive ${archive} is missing expected files" >&2
    exit 1
  fi

  SRC_BIN="${pkg_dir}/bin/nolive"
  SRC_PLIST="${pkg_dir}/Info.plist"
  if [ -f "${pkg_dir}/AppIcon.icns" ]; then
    SRC_ICON="${pkg_dir}/AppIcon.icns"
  fi
}

build_from_source() {
  local cargo_bin toolchain_dir build_path
  cargo_bin="$(resolve_cargo)"
  toolchain_dir="$(dirname "$cargo_bin")"
  build_path="${toolchain_dir}:/usr/bin:/bin:/usr/sbin:/sbin"

  echo "==> Building NoLive from source (${HOST_ARCH})..."
  env "PATH=${build_path}" "RUSTC=${toolchain_dir}/rustc" \
    "$cargo_bin" build --manifest-path "${ROOT_DIR}/Cargo.toml" --release

  SRC_BIN="${ROOT_DIR}/target/release/nolive"
  SRC_PLIST="${ROOT_DIR}/Info.plist"
  if [ -f "${ROOT_DIR}/assets/AppIcon.icns" ]; then
    SRC_ICON="${ROOT_DIR}/assets/AppIcon.icns"
  fi
  if [ ! -x "$SRC_BIN" ]; then
    echo "error: built binary not found at ${SRC_BIN}" >&2
    exit 1
  fi
}

CLI_LINK_PATH=""
CLI_IN_PATH=0

path_contains() {
  case ":${PATH:-}:" in
    *":$1:"*) return 0 ;;
    *) return 1 ;;
  esac
}

rc_has_dir() {
  local rc="$1" dir="$2"
  [ -f "$rc" ] || return 1
  if /usr/bin/grep -Fq "$dir" "$rc"; then
    return 0
  fi
  if [ "$dir" = "${HOME}/.local/bin" ]; then
    # shellcheck disable=SC2016
    if /usr/bin/grep -Fq '$HOME/.local/bin' "$rc" || \
       /usr/bin/grep -Fq '${HOME}/.local/bin' "$rc" || \
       /usr/bin/grep -Fq '~/.local/bin' "$rc"; then
      return 0
    fi
  fi
  return 1
}

ensure_cli_on_path() {
  local target_dir="$1"
  if path_contains "$target_dir"; then
    CLI_IN_PATH=1
    return 0
  fi
  CLI_IN_PATH=0

  local rc_file="" is_fish=0
  case "${SHELL:-/bin/zsh}" in
    */zsh)
      rc_file="${HOME}/.zshrc"
      ;;
    */bash)
      if [ -f "${HOME}/.bash_profile" ] || [ ! -f "${HOME}/.bashrc" ]; then
        rc_file="${HOME}/.bash_profile"
      else
        rc_file="${HOME}/.bashrc"
      fi
      ;;
    */fish)
      rc_file="${HOME}/.config/fish/config.fish"
      is_fish=1
      ;;
    *)
      rc_file="${HOME}/.zshrc"
      ;;
  esac

  if rc_has_dir "$rc_file" "$target_dir"; then
    return 0
  fi

  local rc_dir
  rc_dir="$(dirname "$rc_file")"
  if [ ! -d "$rc_dir" ]; then
    mkdir -p "$rc_dir" 2>/dev/null || return 0
  fi

  if { [ -e "$rc_file" ] && [ -w "$rc_file" ]; } || { [ ! -e "$rc_file" ] && [ -w "$rc_dir" ]; }; then
    local display_dir="$target_dir" display_rc="$rc_file"
    case "$display_dir" in
      "${HOME}/"*) display_dir="~/${display_dir#${HOME}/}" ;;
    esac
    case "$display_rc" in
      "${HOME}/"*) display_rc="~/${display_rc#${HOME}/}" ;;
    esac

    if [ "$is_fish" = "1" ]; then
      if [ "$target_dir" = "${HOME}/.local/bin" ]; then
        # shellcheck disable=SC2016
        printf '\n# Added by NoLive\nfish_add_path "$HOME/.local/bin"\n' >> "$rc_file"
      else
        printf '\n# Added by NoLive\nfish_add_path "%s"\n' "$target_dir" >> "$rc_file"
      fi
    else
      if [ "$target_dir" = "${HOME}/.local/bin" ]; then
        # shellcheck disable=SC2016
        printf '\n# Added by NoLive\nexport PATH="$HOME/.local/bin:$PATH"\n' >> "$rc_file"
      else
        # shellcheck disable=SC2016
        printf '\n# Added by NoLive\nexport PATH="%s:$PATH"\n' "$target_dir" >> "$rc_file"
      fi
    fi
    echo "==> Added ${display_dir} to PATH in ${display_rc} (applies to new Terminal windows)"
  fi
}

link_cli() {
  local target_dir="" candidate=""
  # Prefer a writable candidate that is already in PATH so `nolive` works immediately.
  for candidate in /opt/homebrew/bin /usr/local/bin "${HOME}/.local/bin"; do
    if [ -d "$candidate" ] && [ -w "$candidate" ] && path_contains "$candidate"; then
      target_dir="$candidate"
      break
    fi
  done
  if [ -z "$target_dir" ]; then
    for candidate in /opt/homebrew/bin /usr/local/bin "${HOME}/.local/bin"; do
      if [ -d "$candidate" ] && [ -w "$candidate" ]; then
        target_dir="$candidate"
        break
      fi
    done
  fi
  if [ -z "$target_dir" ]; then
    target_dir="${HOME}/.local/bin"
    mkdir -p "$target_dir"
  fi
  CLI_LINK_PATH="${target_dir}/nolive"
  ln -sf "$APP_BIN" "$CLI_LINK_PATH"
  echo "==> Linked CLI: ${CLI_LINK_PATH} -> ${APP_BIN}"
  ensure_cli_on_path "$target_dir"
}

check_macos_version() {
  if [ "${NOLIVE_SKIP_OS_CHECK:-0}" = "1" ]; then
    return 0
  fi
  local ver
  ver="$(/usr/bin/sw_vers -productVersion 2>/dev/null || echo "0.0")"
  if ! /usr/bin/awk -v v="$ver" 'BEGIN {
    split(v, a, ".");
    maj = a[1] + 0; min = a[2] + 0;
    exit (maj > 27 || (maj == 27 && min >= 3)) ? 0 : 1;
  }'; then
    echo "error: NoLive requires macOS 27.3 or later (detected macOS ${ver})" >&2
    exit 1
  fi
}

do_install() {
  check_macos_version
  if [ "${NOLIVE_FROM_SOURCE:-0}" = "1" ] || { [ -f "${ROOT_DIR}/Cargo.toml" ] && [ -z "$RELEASE_TAG" ]; }; then
    build_from_source
  else
    fetch_prebuilt_release
  fi

  STAGE_TMPDIR="$(/usr/bin/mktemp -d /tmp/nolive-stage.XXXXXX)"
  chmod 0700 "$STAGE_TMPDIR"

  mkdir -p "${STAGE_TMPDIR}/NoLive.app/Contents/MacOS" "${STAGE_TMPDIR}/NoLive.app/Contents/Resources"
  cp "$SRC_PLIST" "${STAGE_TMPDIR}/NoLive.app/Contents/Info.plist"
  cp "$SRC_BIN" "${STAGE_TMPDIR}/NoLive.app/Contents/MacOS/nolive"
  chmod 0755 "${STAGE_TMPDIR}/NoLive.app/Contents/MacOS/nolive"
  if [ -n "$SRC_ICON" ] && [ -f "$SRC_ICON" ]; then
    cp "$SRC_ICON" "${STAGE_TMPDIR}/NoLive.app/Contents/Resources/AppIcon.icns"
  fi

  local sign_id
  sign_id="$(resolve_sign_identity)"
  echo "==> Signing ${APP_BUNDLE} (${sign_id})..."
  case "$sign_id" in
    "Developer ID Application:"*)
      /usr/bin/codesign --force --deep --options runtime --timestamp --sign "$sign_id" "${STAGE_TMPDIR}/NoLive.app"
      ;;
    "-")
      /usr/bin/codesign --force --deep --sign - "${STAGE_TMPDIR}/NoLive.app"
      ;;
    *)
      /usr/bin/codesign --force --deep --options runtime --sign "$sign_id" "${STAGE_TMPDIR}/NoLive.app"
      ;;
  esac

  mkdir -p "$(dirname "$APP_BUNDLE")"
  if [ -x "$APP_BIN" ]; then
    # Stop the previous daemon without restoring/restarting MenuBarAgent during upgrades;
    # fall back to `uninstall` for older builds that predate `nolive stop`.
    "$APP_BIN" stop >/dev/null 2>&1 || "$APP_BIN" uninstall >/dev/null 2>&1 || true
  fi
  rm -rf "$APP_BUNDLE"
  /usr/bin/ditto "${STAGE_TMPDIR}/NoLive.app" "$APP_BUNDLE"
  /usr/bin/touch "$APP_BUNDLE"

  link_cli

  echo "==> Installing LaunchAgent..."
  if [ "$#" -gt 0 ]; then
    "$APP_BIN" install "$@"
  else
    "$APP_BIN" install
  fi

  echo ""
  "$APP_BIN" status
  echo ""
  if [ "$CLI_IN_PATH" = "1" ]; then
    echo "Done! Run \`nolive grant\` and approve the scoped preferences prompt(s) (no Full Disk Access required)."
  else
    local display_bin="${CLI_LINK_PATH:-$APP_BIN}"
    case "$display_bin" in
      "${HOME}/"*) display_bin="~/${display_bin#${HOME}/}" ;;
    esac
    echo "Done! Run \`${display_bin} grant\` now (or open a new Terminal and run \`nolive grant\`) and approve the scoped preferences prompt(s) (no Full Disk Access required)."
  fi
}

do_uninstall() {
  local bundle
  for bundle in /Applications/NoLive.app "${HOME}/Applications/NoLive.app"; do
    if [ -x "${bundle}/Contents/MacOS/nolive" ]; then
      "${bundle}/Contents/MacOS/nolive" uninstall || true
    fi
    if [ -d "$bundle" ]; then
      rm -rf "$bundle"
      echo "Removed ${bundle}"
    fi
  done

  local link
  for link in /opt/homebrew/bin/nolive /usr/local/bin/nolive "${HOME}/.local/bin/nolive"; do
    if [ -L "$link" ]; then
      case "$(readlink "$link")" in
        */NoLive.app/Contents/MacOS/nolive)
          rm -f "$link"
          echo "Removed ${link}"
          ;;
      esac
    fi
  done
  rm -rf "${HOME}/Library/Caches/io.nolive.app" "${HOME}/Library/Logs/NoLive.log"
  echo "NoLive uninstalled."
}

do_status() {
  local bundle
  for bundle in /Applications/NoLive.app "${HOME}/Applications/NoLive.app"; do
    if [ -x "${bundle}/Contents/MacOS/nolive" ]; then
      "${bundle}/Contents/MacOS/nolive" status
      return 0
    fi
  done
  echo "NoLive is not installed."
}

cmd="${1:-install}"
case "$cmd" in
  install)
    if [ "$#" -gt 0 ]; then
      shift
    fi
    if [ "$#" -gt 0 ]; then
      do_install "$@"
    else
      do_install
    fi
    ;;
  uninstall)
    do_uninstall
    ;;
  status)
    do_status
    ;;
  *)
    echo "Usage: $0 [install [DAEMON_OPTS...] | status | uninstall]" >&2
    exit 2
    ;;
esac
