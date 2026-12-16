#!/bin/sh
# Compares Sources/Layout.swift with Kando's src/common/math/index.ts. Usage: tests/angles.sh <kando-src>
set -eu
cd "$(dirname "$0")"
T=$(mktemp -d)
sed "/^import /d" "$1/src/common/math/index.ts" > "$T/math.ts"  # its only import is a type
swiftc -O ../Sources/Layout.swift angles-main/main.swift -o "$T/angles" 2>/dev/null
node angles.mjs "$T/math.ts" > "$T/ts.txt"
"$T/angles" cases.json > "$T/swift.txt"
diff "$T/ts.txt" "$T/swift.txt" && echo "angles match ($(wc -l < "$T/ts.txt" | tr -d ' ') cases)"
