#!/bin/sh
# Prüft die Regeln für Hörposition, Hörzeit ohne Server und das automatische Umschalten (ohne Xcode-Testziel).
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
xcrun swiftc -parse-as-library -o "$out/tests" \
  "$root/abstand/OfflineListening.swift" "$root/tests/OfflineListeningTests.swift"
"$out/tests"
