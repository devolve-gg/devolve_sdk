#!/bin/sh
# Bootstrap from an independently trusted release digest. Use devolve update afterwards.
set -eu
umask 077
fail() { printf '%s\n' "$*" >&2; exit 1; }
[ "$#" = 2 ] || fail 'Usage: install.sh HTTPS_PUBLISHER_OR_DIRECTORY SHA256'
case $(uname -s) in
  Darwin) os=darwin ;;
  Linux) os=linux ;;
  *) fail 'Use the PowerShell installer on Windows.' ;;
esac
case $(uname -m) in
  arm64|aarch64) arch=arm64 ;;
  x86_64|amd64) arch=amd64 ;;
  *) fail 'Unsupported architecture.' ;;
esac
target=$os-$arch
name=devolve-$target.zip
dir=${DEVOLVE_BIN_DIR:-"$HOME/.local/bin"}
case $dir in /*) ;; *) fail 'Use an absolute DEVOLVE_BIN_DIR.' ;; esac
case $2 in *[!a-f0-9]*) fail "Expected the lowercase SHA-256 for $name." ;; esac
[ "${#2}" = 64 ] || fail "Expected the SHA-256 for $name."
mkdir -p "$dir"
dest=$dir/devolve
if [ -e "$dest" ] || [ -L "$dest" ]; then fail "Already installed at $dest. Run devolve update."; fi
stage=$(mktemp -d "$dir/.devolve-install-XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
zip=$stage/release.zip
case $1 in
  https://*)
    status=$(curl -qfsS --proto '=https' --max-time 120 --max-filesize 67108864 \
      -o "$zip" -w '%{http_code}' "${1%/}/agents/publish/$name")
    [ "$status" = 200 ] || fail "Download failed (HTTP $status)." ;;
  /*) cp "$1/$name" "$zip" ;;
  *) fail 'Supply an HTTPS publisher or an absolute directory.' ;;
esac
if command -v sha256sum >/dev/null; then
  digest=$(sha256sum < "$zip")
else
  digest=$(shasum -a 256 < "$zip")
fi
[ "${digest%% *}" = "$2" ] || fail "Checksum mismatch for $name."
unzip -p "$zip" devolve > "$stage/devolve"
chmod 755 "$stage/devolve"
version=$("$stage/devolve" --version)
case $version in "devolve "*"($target,"*) ;; *) fail 'Incorrect release target.' ;; esac
ln "$stage/devolve" "$dest"
printf '%s\n' "Installed $version at $dest" "Add $dir to PATH if needed."
