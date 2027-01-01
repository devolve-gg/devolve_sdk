#!/bin/sh
# Devolve Publisher CLI installer for macOS and Linux.
#
# Trust model:
#   - Running `curl ... | sh` trusts this installer script on first download
#     from GitHub and the pinned Ed25519 root public key embedded below
#     (matching apps/publisher_cli/release/root.pub).
#   - Unless --insecure-checksum-only is set, this script fetches
#     release-keys.json, release-keys.json.sig, downloads.json, and
#     downloads.json.sig from https://devolve.gg/agents/publish (or --source),
#     verifies release-keys.json against the pinned root key, checks the key
#     authorization format and expiration, verifies downloads.json against an
#     authorized release key, and verifies the platform ZIP's SHA-256 digest
#     before extracting and installing the executable.
set -eu
umask 077

ROOT_PUBKEY='p4PxSbLj9/YgH0O9enQ9hi4IeQMgiMNR1FCRkRXvZZQ='

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: install.sh [OPTIONS]

Options:
  --dir DIR                  Install directory (default: ${DEVOLVE_BIN_DIR:-$HOME/.local/bin})
  --source URL_OR_DIR        HTTPS origin or local directory (default: ${DEVOLVE_INSTALL_SOURCE:-https://devolve.gg})
  --sha256 HEX64             Expected lowercase 64-hex SHA-256 for the platform ZIP
  --root-key BASE64          Override embedded Ed25519 root public key (for tests)
  --insecure-checksum-only   Skip Ed25519 verification; verify SHA-256 only
  -h, --help                 Show this help message
EOF
}

INSTALL_DIR=${DEVOLVE_BIN_DIR:-"$HOME/.local/bin"}
SOURCE=${DEVOLVE_INSTALL_SOURCE:-'https://devolve.gg'}
EXPECTED_SHA256=''
ROOT_KEY=$ROOT_PUBKEY
INSECURE_CHECKSUM_ONLY=0

while [ "$#" -gt 0 ]; do
  case $1 in
    --dir)
      [ "$#" -ge 2 ] || fail 'Missing argument for --dir.'
      INSTALL_DIR=$2
      shift 2
      ;;
    --dir=*)
      INSTALL_DIR=${1#--dir=}
      shift
      ;;
    --source)
      [ "$#" -ge 2 ] || fail 'Missing argument for --source.'
      SOURCE=$2
      shift 2
      ;;
    --source=*)
      SOURCE=${1#--source=}
      shift
      ;;
    --sha256)
      [ "$#" -ge 2 ] || fail 'Missing argument for --sha256.'
      EXPECTED_SHA256=$2
      shift 2
      ;;
    --sha256=*)
      EXPECTED_SHA256=${1#--sha256=}
      shift
      ;;
    --root-key)
      [ "$#" -ge 2 ] || fail 'Missing argument for --root-key.'
      ROOT_KEY=$2
      shift 2
      ;;
    --root-key=*)
      ROOT_KEY=${1#--root-key=}
      shift
      ;;
    --insecure-checksum-only)
      INSECURE_CHECKSUM_ONLY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail "Unknown option: $1"
      ;;
  esac
done

case $INSTALL_DIR in
  /*) ;;
  *) fail "Install directory must be an absolute path: $INSTALL_DIR" ;;
esac

case $SOURCE in
  https://?* | /*) ;;
  *) fail 'Supply an https:// origin or an absolute local directory for --source.' ;;
esac

if [ -n "$EXPECTED_SHA256" ]; then
  case $EXPECTED_SHA256 in
    *[!a-f0-9]*) fail 'Expected --sha256 to be a 64-character lowercase hexadecimal SHA-256 digest.' ;;
  esac
  [ "${#EXPECTED_SHA256}" = 64 ] || fail 'Expected --sha256 to be a 64-character lowercase hexadecimal SHA-256 digest.'
fi

case $(uname -s) in
  Darwin) os=darwin ;;
  Linux) os=linux ;;
  MINGW*|MSYS*|CYGWIN*)
    fail 'Use PowerShell on Windows: irm https://raw.githubusercontent.com/devolve-gg/devolve_sdk/master/install.ps1 | iex'
    ;;
  *) fail "Unsupported operating system: $(uname -s)" ;;
esac

case $(uname -m) in
  arm64|aarch64) arch=arm64 ;;
  x86_64|amd64) arch=amd64 ;;
  *) fail "Unsupported architecture: $(uname -m)" ;;
esac

target=$os-$arch
name=devolve-$target.zip

command -v unzip >/dev/null 2>&1 || fail 'unzip is required.'
command -v awk >/dev/null 2>&1 || fail 'awk is required.'

if command -v sha256sum >/dev/null 2>&1; then
  sha256_file() {
    digest=$(sha256sum < "$1")
    printf '%s\n' "${digest%% *}"
  }
elif command -v shasum >/dev/null 2>&1; then
  sha256_file() {
    digest=$(shasum -a 256 < "$1")
    printf '%s\n' "${digest%% *}"
  }
else
  fail 'sha256sum or shasum is required.'
fi

case $SOURCE in
  https://*)
    command -v curl >/dev/null 2>&1 || fail 'curl is required.'
    ;;
esac

OPENSSL_BIN=''
if [ "$INSECURE_CHECKSUM_ONLY" = 0 ]; then
  [ -n "$ROOT_KEY" ] || fail 'Root public key must not be empty.'
  if command -v openssl >/dev/null 2>&1; then
    OPENSSL_BIN=$(command -v openssl)
  fi
  case $("$OPENSSL_BIN" version 2>/dev/null || true) in
    ''|LibreSSL*)
      for candidate in \
        /opt/homebrew/bin/openssl \
        /opt/homebrew/opt/openssl@3/bin/openssl \
        /usr/local/opt/openssl@3/bin/openssl \
        /usr/local/bin/openssl
      do
        if [ -x "$candidate" ]; then
          case $("$candidate" version 2>/dev/null || true) in
            OpenSSL*)
              OPENSSL_BIN=$candidate
              break
              ;;
          esac
        fi
      done
      ;;
  esac
  [ -n "$OPENSSL_BIN" ] || fail 'openssl is required for Ed25519 verification (or pass --insecure-checksum-only).'
  case $("$OPENSSL_BIN" version 2>/dev/null || true) in
    LibreSSL*)
      fail 'OpenSSL with Ed25519 support is required (macOS LibreSSL does not support Ed25519; install openssl via Homebrew or pass --insecure-checksum-only).'
      ;;
  esac
fi

tmp=''
stage=''
cleanup() {
  [ -n "$tmp" ] && rm -rf "$tmp"
  [ -n "$stage" ] && rm -rf "$stage"
}
trap cleanup EXIT
trap 'cleanup; exit 129' HUP
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

tmp=$(mktemp -d "${TMPDIR:-/tmp}/devolve-install.XXXXXXXX")

fetch_file() {
  filename=$1
  dest=$2
  case $SOURCE in
    https://*)
      url="${SOURCE%/}/agents/publish/$filename"
      if ! status=$(curl -qfsS --proto '=https' --max-time 120 --max-filesize 67108864 \
        -o "$dest" -w '%{http_code}' "$url"); then
        fail "Failed to download $url."
      fi
      [ "$status" = 200 ] || fail "Download failed for $url (HTTP $status)."
      ;;
    /*)
      src="${SOURCE%/}/$filename"
      [ -f "$src" ] || fail "Missing release file: $src"
      cp "$src" "$dest"
      ;;
  esac
}

verify_ed25519() {
  key_b64=$1
  data_file=$2
  sig_file=$3
  case $key_b64 in
    ''|*[!A-Za-z0-9+/=]*) return 1 ;;
  esac
  [ "${#key_b64}" = 44 ] || return 1
  sig_bytes=$(wc -c < "$sig_file" | tr -d '[:space:]')
  [ "$sig_bytes" = 64 ] || return 1
  key_raw="$tmp/key.raw"
  key_pem="$tmp/key.pem"
  printf '%s' "$key_b64" | "$OPENSSL_BIN" base64 -d -A > "$key_raw" 2>/dev/null || return 1
  key_bytes=$(wc -c < "$key_raw" | tr -d '[:space:]')
  [ "$key_bytes" = 32 ] || return 1
  {
    printf '%s\n' '-----BEGIN PUBLIC KEY-----'
    {
      printf '\060\052\060\005\006\003\053\145\160\003\041\000'
      cat "$key_raw"
    } | "$OPENSSL_BIN" base64 -e
    printf '%s\n' '-----END PUBLIC KEY-----'
  } > "$key_pem"
  "$OPENSSL_BIN" pkeyutl -verify -pubin -inkey "$key_pem" -rawin \
    -in "$data_file" -sigfile "$sig_file" >/dev/null 2>&1
}

json_query() {
  awk -v mode="$1" -v arg1="$2" -v arg2="$3" '
    function jfail(msg) {
      printf "%s\n", msg > "/dev/stderr"
      exit 1
    }
    function skip_ws(   c) {
      while (pos <= len) {
        c = substr(src, pos, 1)
        if (c == " " || c == "\t" || c == "\r" || c == "\n") {
          pos++
        } else {
          break
        }
      }
    }
    function parse_string(   c, esc, out, hex) {
      if (substr(src, pos, 1) != "\"") jfail("Invalid JSON string.")
      pos++
      out = ""
      while (pos <= len) {
        c = substr(src, pos, 1)
        pos++
        if (c == "\"") return out
        if (c == "\\") {
          if (pos > len) jfail("Unterminated JSON escape.")
          esc = substr(src, pos, 1)
          pos++
          if (esc == "\"" || esc == "\\" || esc == "/") out = out esc
          else if (esc == "b") out = out "\b"
          else if (esc == "f") out = out "\f"
          else if (esc == "n") out = out "\n"
          else if (esc == "r") out = out "\r"
          else if (esc == "t") out = out "\t"
          else if (esc == "u") {
            if (pos + 3 > len) jfail("Invalid JSON unicode escape.")
            hex = substr(src, pos, 4)
            if (hex !~ /^[0-9A-Fa-f]+$/) jfail("Invalid JSON unicode escape.")
            pos += 4
            out = out "\\u" hex
          } else {
            jfail("Invalid JSON escape.")
          }
        } else {
          out = out c
        }
      }
      jfail("Unterminated JSON string.")
    }
    function parse_number(   start, c) {
      start = pos
      if (substr(src, pos, 1) == "-") pos++
      if (pos > len) jfail("Invalid JSON number.")
      c = substr(src, pos, 1)
      if (c == "0") {
        pos++
      } else if (c >= "1" && c <= "9") {
        pos++
        while (pos <= len) {
          c = substr(src, pos, 1)
          if (c >= "0" && c <= "9") pos++
          else break
        }
      } else {
        jfail("Invalid JSON number.")
      }
      if (pos <= len && substr(src, pos, 1) == ".") {
        pos++
        if (pos > len || substr(src, pos, 1) < "0" || substr(src, pos, 1) > "9") {
          jfail("Invalid JSON fraction.")
        }
        while (pos <= len) {
          c = substr(src, pos, 1)
          if (c >= "0" && c <= "9") pos++
          else break
        }
      }
      if (pos <= len && (substr(src, pos, 1) == "e" || substr(src, pos, 1) == "E")) {
        pos++
        if (pos <= len && (substr(src, pos, 1) == "+" || substr(src, pos, 1) == "-")) pos++
        if (pos > len || substr(src, pos, 1) < "0" || substr(src, pos, 1) > "9") {
          jfail("Invalid JSON exponent.")
        }
        while (pos <= len) {
          c = substr(src, pos, 1)
          if (c >= "0" && c <= "9") pos++
          else break
        }
      }
      return substr(src, start, pos - start)
    }
    function parse_literal(path) {
      if (substr(src, pos, 4) == "true") {
        typ[path] = "bool"; val[path] = "true"; pos += 4
      } else if (substr(src, pos, 5) == "false") {
        typ[path] = "bool"; val[path] = "false"; pos += 5
      } else if (substr(src, pos, 4) == "null") {
        typ[path] = "null"; val[path] = "null"; pos += 4
      } else {
        jfail("Invalid JSON literal.")
      }
    }
    function parse_array(path,   n, c) {
      typ[path] = "arr"
      pos++
      skip_ws()
      n = 0
      if (substr(src, pos, 1) == "]") {
        pos++
        arr_len[path] = 0
        return
      }
      while (1) {
        parse_value(path SUBSEP n)
        n++
        skip_ws()
        c = substr(src, pos, 1)
        if (c == ",") {
          pos++
        } else if (c == "]") {
          pos++
          break
        } else {
          jfail("Invalid JSON array.")
        }
      }
      arr_len[path] = n
    }
    function parse_object(path,   k, c) {
      typ[path] = "obj"
      pos++
      skip_ws()
      if (substr(src, pos, 1) == "}") {
        pos++
        return
      }
      while (1) {
        skip_ws()
        if (substr(src, pos, 1) != "\"") jfail("Expected JSON object key.")
        k = parse_string()
        skip_ws()
        if (substr(src, pos, 1) != ":") jfail("Expected colon in JSON object.")
        pos++
        parse_value(path SUBSEP k)
        skip_ws()
        c = substr(src, pos, 1)
        if (c == ",") {
          pos++
        } else if (c == "}") {
          pos++
          break
        } else {
          jfail("Invalid JSON object.")
        }
      }
    }
    function parse_value(path,   c) {
      skip_ws()
      if (pos > len) jfail("Unexpected end of JSON.")
      c = substr(src, pos, 1)
      if (c == "{") {
        parse_object(path)
      } else if (c == "[") {
        parse_array(path)
      } else if (c == "\"") {
        typ[path] = "str"
        val[path] = parse_string()
      } else if (c == "t" || c == "f" || c == "n") {
        parse_literal(path)
      } else if (c == "-" || (c >= "0" && c <= "9")) {
        typ[path] = "num"
        val[path] = parse_number()
      } else {
        jfail("Unexpected JSON token.")
      }
    }
    { src = src $0 "\n" }
    END {
      len = length(src)
      pos = 1
      parse_value("")
      skip_ws()
      if (pos <= len) jfail("Trailing data after JSON value.")

      if (mode == "release-keys") {
        now = arg1 + 0
        root_key = arg2
        if (typ[""] != "obj") jfail("Invalid release-keys.json: expected object.")
        if (typ["", "type"] != "str" || val["", "type"] != "devolve-cli-release-keys") {
          jfail("Invalid release-keys.json type.")
        }
        if (typ["", "format"] != "num" || val["", "format"] != "1") {
          jfail("Invalid release-keys.json format.")
        }
        if (typ["", "expires"] != "num" || val["", "expires"] !~ /^[0-9]+$/) {
          jfail("Invalid release-keys.json expiry.")
        }
        if ((val["", "expires"] + 0) <= now) {
          jfail("The release key authorization has expired.")
        }
        if (typ["", "keys"] != "arr" || arr_len["", "keys"] < 1 || arr_len["", "keys"] > 8) {
          jfail("Invalid release-keys.json key list.")
        }
        for (i = 0; i < arr_len["", "keys"]; i++) {
          k = val["", "keys", i]
          if (typ["", "keys", i] != "str" || k == "") {
            jfail("Invalid release key entry.")
          }
          if (k == root_key) {
            jfail("Release key authorization must not include the root key.")
          }
          print k
        }
      } else if (mode == "downloads") {
        t = arg1
        expected_file = arg2
        if (typ[""] != "obj") jfail("Invalid downloads.json: expected object.")
        if (typ["", t] != "obj") jfail("Release target not found in downloads.json: " t)
        if (typ["", t, "file"] != "str" || val["", t, "file"] != expected_file) {
          jfail("Unexpected archive filename in downloads.json for " t)
        }
        sha = val["", t, "sha256"]
        if (typ["", t, "sha256"] != "str" || length(sha) != 64 || sha !~ /^[a-f0-9]+$/) {
          jfail("Invalid sha256 in downloads.json for " t)
        }
        print sha
      } else {
        jfail("Unknown JSON query mode.")
      }
    }
  '
}

fetch_file 'downloads.json' "$tmp/downloads.json"

if [ "$INSECURE_CHECKSUM_ONLY" = 0 ]; then
  fetch_file 'release-keys.json' "$tmp/release-keys.json"
  fetch_file 'release-keys.json.sig' "$tmp/release-keys.json.sig"
  fetch_file 'downloads.json.sig' "$tmp/downloads.json.sig"

  verify_ed25519 "$ROOT_KEY" "$tmp/release-keys.json" "$tmp/release-keys.json.sig" ||
    fail 'release-keys.json signature verification failed against the pinned root key.'

  now=$(date +%s)
  authorized_keys=$(json_query 'release-keys' "$now" "$ROOT_KEY" < "$tmp/release-keys.json") ||
    fail 'Invalid or expired release-keys.json.'

  verified_downloads=0
  for release_key in $authorized_keys; do
    if verify_ed25519 "$release_key" "$tmp/downloads.json" "$tmp/downloads.json.sig"; then
      verified_downloads=1
      break
    fi
  done
  [ "$verified_downloads" = 1 ] ||
    fail 'downloads.json signature verification failed against all authorized release keys.'
fi

manifest_sha256=$(json_query 'downloads' "$target" "$name" < "$tmp/downloads.json") ||
  fail "Failed to read manifest entry for $target."

if [ -n "$EXPECTED_SHA256" ] && [ "$manifest_sha256" != "$EXPECTED_SHA256" ]; then
  fail "Manifest SHA-256 ($manifest_sha256) does not match --sha256 ($EXPECTED_SHA256)."
fi

fetch_file "$name" "$tmp/$name"
actual_sha256=$(sha256_file "$tmp/$name")
[ "$actual_sha256" = "$manifest_sha256" ] || fail "Checksum mismatch for $name."

mkdir -p "$INSTALL_DIR"
stage=$(mktemp -d "$INSTALL_DIR/.devolve-install-XXXXXXXX")
unzip -p "$tmp/$name" devolve > "$stage/devolve" || fail "Failed to extract devolve from $name."
chmod 755 "$stage/devolve"

version=$("$stage/devolve" --version) || fail 'Extracted binary failed --version check.'
case $version in
  "devolve "*"($target,"*) ;;
  *) fail "Incorrect release target (got: $version, expected target: $target)." ;;
esac

mv -f "$stage/devolve" "$INSTALL_DIR/devolve"
printf '%s\n' "Installed $version at $INSTALL_DIR/devolve"
case ":${PATH:-}:" in
  *":$INSTALL_DIR:"*) ;;
  *) printf '%s\n' "Add $INSTALL_DIR to PATH if needed." ;;
esac
