#!/usr/bin/env bash
# Verify every primary key in a gpg --show-keys --with-colons listing.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <fingerprint> <listing-file>" >&2
  exit 64
fi

# A subkey has its own fingerprint. Count primary records separately so a
# missing primary fingerprint cannot hide an extra key.
awk -F: -v expected="$1" '
  $1 == "pub" { primaries++; pending = 1; next }
  $1 == "sub" { pending = 0; next }
  $1 == "fpr" && pending {
    pending = 0
    if ($10 != "") {
      fingerprints = fingerprints (count ? " " : "") $10
      count++
    }
  }
  END {
    if (primaries == 1 && count == 1 && fingerprints == expected) exit 0
    printf "error: the key file holds %d key(s) (%s); expected only %s\n", \
      primaries, (count ? fingerprints : "none"), expected
    exit 1
  }
' "$2" >&2
