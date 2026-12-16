#!/bin/sh
# Bumps VERSION, commits it, and publishes a GitHub release with PieMenu.zip;
# installed apps then offer it as an update.
# Usage: ./release.sh [patch|minor|major]   (default: patch). Needs gh, authenticated.
set -eu
cd "$(dirname "$0")"
if [ -n "$(git status --porcelain)" ]; then echo "Commit your changes first." >&2; exit 1; fi
# An ad hoc signed release would cost every installed copy its Accessibility permission.
if [ ! -f "$HOME/Library/Keychains/piemenu-signing.keychain-db" ]; then echo "No PieMenu Signing keychain on this Mac." >&2; exit 1; fi
VERSION=$(awk -F. -v part="${1:-patch}" '{
  if (part == "major") { $1++; $2 = 0; $3 = 0 }
  else if (part == "minor") { $2++; $3 = 0 }
  else if (part == "patch") { $3++ }
  else { exit 1 }
  print $1 "." $2 "." $3 }' VERSION) || { echo "Usage: $0 [patch|minor|major]" >&2; exit 1; }
echo "$VERSION" > VERSION
./build.sh || { git checkout VERSION; exit 1; }
git commit -q -m "Release v$VERSION" VERSION
git push origin HEAD
trap 'rm -f PieMenu.zip' EXIT
ditto -c -k --keepParent PieMenu.app PieMenu.zip
gh release create "v$VERSION" PieMenu.zip --title "PieMenu $VERSION" --generate-notes --target "$(git rev-parse HEAD)"
