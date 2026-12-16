#!/bin/sh
# Publishes VERSION as a GitHub release with PieMenu.zip; installed apps offer it as an update.
# Bump VERSION first. Needs gh, authenticated.
set -eu
cd "$(dirname "$0")"
VERSION=$(cat VERSION)
./build.sh
rm -f PieMenu.zip
ditto -c -k --keepParent PieMenu.app PieMenu.zip
git push origin HEAD
gh release create "v$VERSION" PieMenu.zip --title "PieMenu $VERSION" --generate-notes --target "$(git rev-parse HEAD)"
rm PieMenu.zip
