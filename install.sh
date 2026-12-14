#!/bin/sh
# POSIX sh on purpose: stock FreeBSD has no bash (its default shell is sh)
# and no curl (it ships fetch(1) instead). This script must run under a
# plain Bourne-style shell everywhere: Linux, macOS, and FreeBSD.
set -eu

APP_NAME="ns"
FOLDER_NAME="norsa"
BASE_URL="https://sadikahasan6.github.io/norsa/dist"
INSTALL_DIR="$HOME/.$FOLDER_NAME/bin"

# 1. Detect OS and Architecture
OS=$(uname -s | tr '[:upper:]' '[:lower:]')
ARCH=$(uname -m)

case "$OS" in
  darwin)  OS="darwin" ;;
  linux)   OS="linux" ;;
  freebsd) OS="freebsd" ;;
  *)       echo "Unsupported OS: $OS"; exit 1 ;;
esac

case "$ARCH" in
  x86_64 | amd64)  ARCH="x64" ;;
  arm64 | aarch64) ARCH="arm64" ;;
  *)               echo "Unsupported architecture: $ARCH"; exit 1 ;;
esac

TARGET="${APP_NAME}-${OS}-${ARCH}"
URL="${BASE_URL}/${TARGET}.tar.gz"

download() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$URL" -o "$1"
  elif command -v fetch >/dev/null 2>&1; then
    fetch -o "$1" "$URL"
  else
    echo "error: install curl (pkg install curl) to download $URL" >&2
    exit 1
  fi
}

# 2. Download and Extract
mkdir -p "$INSTALL_DIR"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

verify_checksum() {
  # $1 = downloaded file, $2 = archive basename. Fails closed: any missing
  # piece (checksums file, hash tool, mismatch) aborts the install.
  sums_file="$TMP_DIR/checksums.txt"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$BASE_URL/checksums.txt" -o "$sums_file"
  elif command -v fetch >/dev/null 2>&1; then
    fetch -o "$sums_file" "$BASE_URL/checksums.txt"
  else
    echo "error: cannot verify download (need curl or fetch)" >&2
    exit 1
  fi
  expected=$(awk -v n="$2" '$2 == n {print $1; exit}' "$sums_file")
  if [ -z "$expected" ]; then
    echo "error: no checksum published for $2; refusing to install" >&2
    exit 1
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum "$1" | awk '{print $1}')
  elif command -v shasum >/dev/null 2>&1; then
    actual=$(shasum -a 256 "$1" | awk '{print $1}')
  elif command -v openssl >/dev/null 2>&1; then
    actual=$(openssl dgst -sha256 "$1" | awk '{print $NF}')
  else
    echo "error: no sha256 tool (sha256sum, shasum, or openssl) to verify download" >&2
    exit 1
  fi
  if [ "$actual" != "$expected" ]; then
    echo "error: checksum mismatch for $2 (expected $expected, got $actual); refusing to install" >&2
    exit 1
  fi
  echo "Checksum verified."
}

echo "Downloading Norsa ($OS-$ARCH)..."
download "$TMP_DIR/$TARGET.tar.gz"
verify_checksum "$TMP_DIR/$TARGET.tar.gz" "$TARGET.tar.gz"
tar -xzf "$TMP_DIR/$TARGET.tar.gz" -C "$INSTALL_DIR"
chmod +x "$INSTALL_DIR/$APP_NAME"

# macOS marks files that a browser or Mail saved with a quarantine flag, and
# Gatekeeper then refuses to run the unsigned binary. curl does not set it,
# but clearing it is harmless and covers an archive moved from Downloads.
if [ "$OS" = "darwin" ] && command -v xattr >/dev/null 2>&1; then
    xattr -d com.apple.quarantine "$INSTALL_DIR/$APP_NAME" 2>/dev/null || true
fi

# 3. Add to PATH
SHELL_PROFILE=""
case "${SHELL:-}" in
  */zsh)  SHELL_PROFILE="$HOME/.zshrc" ;;
  */bash) SHELL_PROFILE="$HOME/.bashrc" ;;
  */sh)   SHELL_PROFILE="$HOME/.profile" ;;
esac

if [ -n "$SHELL_PROFILE" ] && ! grep -q "$INSTALL_DIR" "$SHELL_PROFILE" 2>/dev/null; then
  printf "\n# Norsa\nexport PATH=\"%s:\$PATH\"\n" "$INSTALL_DIR" >> "$SHELL_PROFILE"
  echo "Added $INSTALL_DIR to $SHELL_PROFILE"
fi

echo "Norsa ($APP_NAME) installed to $INSTALL_DIR/$APP_NAME"
echo "Restart your terminal or run: export PATH=\"$INSTALL_DIR:\$PATH\""
