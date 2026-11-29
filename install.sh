#!/bin/sh
# Installs oi from GitHub Releases on Linux and macOS.
#
#   curl -fsSL https://github.com/egoist/oi/releases/latest/download/install.sh | sh
#
# Environment:
#   OI_VERSION      version to install, e.g. 0.2.0 (default: the latest release)
#   OI_INSTALL_DIR  directory for the binary (default: ~/.local/bin)
set -eu

REPO="egoist/oi"
DIR="${OI_INSTALL_DIR:-$HOME/.local/bin}"

err() { printf 'oi install: %s\n' "$*" >&2; exit 1; }

case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=darwin ;;
  MINGW* | MSYS* | CYGWIN*) err "on Windows, run in PowerShell: irm https://github.com/$REPO/releases/latest/download/install.ps1 | iex" ;;
  *) err "unsupported OS: $(uname -s)" ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) arch=x64 ;;
  arm64 | aarch64) arch=arm64 ;;
  *) err "unsupported CPU: $(uname -m)" ;;
esac
if [ "$os" = darwin ] && [ "$arch" = x64 ]; then
  err "there is no Intel macOS build; on an Apple silicon Mac, run this from a native (not Rosetta) terminal"
fi
asset="oi-$os-$arch"

releases="${OI_RELEASES_URL:-https://github.com/$REPO/releases}"
if [ -n "${OI_VERSION:-}" ]; then
  base="$releases/download/v${OI_VERSION#v}"
else
  base="$releases/latest/download"
fi

if command -v curl >/dev/null 2>&1; then
  fetch() { curl -fsSL --retry 3 -o "$2" "$1"; }
elif command -v wget >/dev/null 2>&1; then
  fetch() { wget -q -O "$2" "$1"; }
else
  err "needs curl or wget"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM

printf 'Downloading %s\n' "$base/$asset"
fetch "$base/$asset" "$tmp/$asset" || err "download failed: $base/$asset"
fetch "$base/checksums.txt" "$tmp/checksums.txt" || err "download failed: $base/checksums.txt"

want=$(awk -v a="$asset" '$2 == a || $2 == "*"a { print $1 }' "$tmp/checksums.txt")
[ -n "$want" ] || err "checksums.txt has no entry for $asset"
if command -v sha256sum >/dev/null 2>&1; then
  got=$(sha256sum "$tmp/$asset" | awk '{ print $1 }')
else
  got=$(shasum -a 256 "$tmp/$asset" | awk '{ print $1 }')
fi
[ "$got" = "$want" ] || err "checksum mismatch for $asset"

mkdir -p "$DIR"
chmod 755 "$tmp/$asset"
mv -f "$tmp/$asset" "$DIR/oi"
printf 'Installed %s to %s\n' "$("$DIR/oi" --version 2>/dev/null || echo oi)" "$DIR/oi"

if [ "$os" = linux ] && command -v ldconfig >/dev/null 2>&1 && ! ldconfig -p 2>/dev/null | grep -q 'libcurl\.so\.4'; then
  echo "note: oi needs libcurl (Debian/Ubuntu: sudo apt install libcurl4; Fedora: sudo dnf install libcurl)"
fi
case ":$PATH:" in
  *":$DIR:"*) ;;
  *) printf '\n%s is not on your PATH. Add this to your shell profile:\n  export PATH="%s:$PATH"\n' "$DIR" "$DIR" ;;
esac
echo "oi keeps itself up to date (oi update; set \"auto_update\": false in ~/.config/oi/config.json to stop)."
