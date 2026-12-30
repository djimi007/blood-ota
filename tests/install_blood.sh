#!/usr/bin/env bash
# CI only: installs the Blood release named by BLOOD_VERSION and checks its hash.
#   tests/install_blood.sh ARCHIVE_ENDING
set -euo pipefail
file=blood-$BLOOD_VERSION-$1
dir=$HOME/blood; mkdir -p "$dir"; cd "$dir"
gh release download "v$BLOOD_VERSION" -R anomalyco/blood -p "$file" -p SHA256SUMS.txt
want=$(tr -d '\r*' < SHA256SUMS.txt | awk -v f="$file" '$2 == f { print $1 }')
have=$(openssl dgst -sha256 -r "$file" | cut -d' ' -f1)
[ -n "$want" ] && [ "$want" = "$have" ] || { echo "wrong hash for $file"; exit 1; }
case "$file" in *.zip) /c/Windows/System32/tar.exe -xf "$file" ;; *) tar xzf "$file" ;; esac
bin=$(dirname "$(find "$dir" -type f \( -name blood -o -name blood.exe \) | head -1)")
if command -v cygpath >/dev/null; then cygpath -w "$bin" >> "$GITHUB_PATH"; else echo "$bin" >> "$GITHUB_PATH"; fi
PATH=$bin:$PATH blood --version
