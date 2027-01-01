#!/bin/bash
set -euo pipefail

binary=${1:?expected the compiled publisher executable}
keychain=${MACOS_SIGNING_KEYCHAIN:?expected a signing keychain}
identity=${MACOS_SIGNING_IDENTITY:?expected a Developer ID Application identity}

codesign --force --timestamp --options runtime \
  --keychain "$keychain" --sign "$identity" \
  --entitlements tool/macos-entitlements.plist "$binary"
codesign --verify --strict --verbose=2 \
  -R '=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$binary"
"$binary" --help
