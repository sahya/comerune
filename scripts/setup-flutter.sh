#!/usr/bin/env bash
# Flutter SDK setup script for Claude Code sessions.
# Installs Flutter to ~/tools/flutter if not present,
# then runs flutter pub get for the project.
#
# This script is idempotent - safe to run multiple times.

set -euo pipefail

FLUTTER_DIR="$HOME/tools/flutter"
FLUTTER_BIN="$FLUTTER_DIR/bin/flutter"
FLUTTER_CHANNEL="stable"

# Keep both values equal to `flutter-version` and the "bundle SHA-256" anchor
# in .github/workflows/test.yml; pubspec.yaml resolves only on a matching SDK.
# test/scripts/setup_flutter_test.dart fails when they drift apart.
FLUTTER_VERSION="3.47.9"
FLUTTER_SHA256="25ed8c3c29d51a7353f2a944310b478af8214920639524b19c50a19e6c044c5a"

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

# ---------- helpers ----------
info()  { echo "[flutter-setup] $*"; }
error() { echo "[flutter-setup] ERROR: $*" >&2; }

# Prints the version of the SDK in FLUTTER_DIR, e.g. "3.47.9".
installed_version() {
  "$FLUTTER_BIN" --version 2>/dev/null | awk '$1 == "Flutter" { print $2 }'
}

# Checks the archive against FLUTTER_SHA256; deletes it and fails on mismatch.
verify_archive() {
  local file="$1"
  local actual
  actual="$(sha256sum "$file" | awk '{ print $1 }')"

  if [ "$actual" != "$FLUTTER_SHA256" ]; then
    error "SHA-256 mismatch for the Flutter $FLUTTER_VERSION archive"
    error "  expected: $FLUTTER_SHA256"
    error "  actual:   $actual"
    rm -f "$file"
    return 1
  fi

  info "Archive SHA-256 OK"
}

main() {
  # ---------- skip if already installed ----------
  if [ -x "$FLUTTER_BIN" ]; then
    local current
    current="$(installed_version)"
    info "Flutter already installed: $current"
    if [ "$current" != "$FLUTTER_VERSION" ]; then
      # Never replace an existing SDK: other projects may depend on it.
      error "This project expects Flutter $FLUTTER_VERSION (the version CI uses)."
      error "Update $FLUTTER_DIR if 'flutter pub get' fails below."
    fi
    export PATH="$FLUTTER_DIR/bin:$PATH"

    # Ensure dependencies are resolved
    if [ -f "$PROJECT_DIR/pubspec.yaml" ]; then
      cd "$PROJECT_DIR"
      info "Running flutter pub get..."
      "$FLUTTER_BIN" pub get --no-example 2>&1 | tail -3
    fi
    return 0
  fi

  # ---------- install ----------
  info "Installing Flutter SDK $FLUTTER_VERSION ($FLUTTER_CHANNEL) to $FLUTTER_DIR ..."
  mkdir -p "$HOME/tools"

  # Download
  local url="https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_${FLUTTER_VERSION}-stable.tar.xz"
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  local archive="$TMP_DIR/flutter_linux.tar.xz"

  info "Downloading Flutter SDK..."
  curl -fSL --retry 3 --retry-delay 5 -o "$archive" "$url"
  verify_archive "$archive"

  # Extract
  info "Extracting..."
  tar -xf "$archive" -C "$HOME/tools"

  # Verify
  if [ ! -x "$FLUTTER_BIN" ]; then
    error "Installation failed - $FLUTTER_BIN not found"
    exit 1
  fi

  export PATH="$FLUTTER_DIR/bin:$PATH"

  # Fix git safe directory issue (Flutter SDK is extracted with different owner)
  git config --global --add safe.directory "$FLUTTER_DIR" 2>/dev/null || true

  info "Flutter installed successfully:"
  "$FLUTTER_BIN" --version

  # ---------- precache & pub get ----------
  info "Running flutter precache..."
  "$FLUTTER_BIN" precache --no-ios --no-macos --no-windows --no-web --no-fuchsia --no-linux 2>&1 | tail -3

  if [ -f "$PROJECT_DIR/pubspec.yaml" ]; then
    cd "$PROJECT_DIR"
    info "Running flutter pub get..."
    "$FLUTTER_BIN" pub get --no-example 2>&1 | tail -3
  fi

  info "Setup complete. Flutter is ready at $FLUTTER_DIR"
}

# Run main only when executed directly; sourcing just loads the functions.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
