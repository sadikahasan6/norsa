#!/usr/bin/env bash
set -euo pipefail

APP_NAME="ns"
FOLDER_NAME="norsa"
BASE_URL="https://sadikahasan6.codeberg.page/norsa/dist"
INSTALL_DIR="$HOME/.$FOLDER_NAME/bin"

# 1. Detect OS and Architecture
OS=$(uname -s | tr '[:upper:]' '[:lower:]')
ARCH=$(uname -m)

case "$OS" in
  darwin) OS="darwin" ;;
  linux)  OS="linux" ;;
  *)      echo "Unsupported OS: $OS"; exit 1 ;;
esac

case "$ARCH" in
  x86_64 | amd64)  ARCH="x64" ;;
  arm64 | aarch64) ARCH="arm64" ;;
  *)               echo "Unsupported architecture: $ARCH"; exit 1 ;;
esac

TARGET="${APP_NAME}-${OS}-${ARCH}"
URL="${BASE_URL}/${TARGET}.tar.gz"

# 2. Download and Extract
mkdir -p "$INSTALL_DIR"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Downloading Norsa ($OS-$ARCH)..."
curl -fsSL "$URL" -o "$TMP_DIR/$TARGET.tar.gz"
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
esac

if [[ -n "$SHELL_PROFILE" ]] && ! grep -q "$INSTALL_DIR" "$SHELL_PROFILE" 2>/dev/null; then
  printf "\n# Norsa\nexport PATH=\"%s:\$PATH\"\n" "$INSTALL_DIR" >> "$SHELL_PROFILE"
  echo "Added $INSTALL_DIR to $SHELL_PROFILE"
fi

echo "Norsa ($APP_NAME) installed to $INSTALL_DIR/$APP_NAME"
echo "Restart your terminal or run: export PATH=\"$INSTALL_DIR:\$PATH\""