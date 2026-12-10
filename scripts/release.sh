#!/bin/bash
# Builds, notarizes and publishes Ferry as a GitHub release. Installed copies of Ferry check
# UPDATE_URL (the latest release's latest.json) and offer the update to everyone automatically.
#   1. Bump VERSION, write RELEASE_NOTES, commit and push.
#   2. ./scripts/release.sh
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="$(cat VERSION)"
TAG="v$VERSION"
REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner)"

if ! git diff --quiet || ! git diff --cached --quiet; then echo "Commit your changes first." >&2; exit 1; fi
git fetch -q origin
if [ -z "$(git branch -r --contains HEAD)" ]; then echo "Push this commit first (the release is tagged on it)." >&2; exit 1; fi
if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then echo "$TAG is already released. Bump VERSION." >&2; exit 1; fi

# The zip link in latest.json is pinned to this release, so older feeds never point at a newer zip.
DOWNLOAD_BASE="https://github.com/$REPO/releases/download/$TAG" NOTARIZE=1 ./scripts/build-app.sh

gh release create "$TAG" -R "$REPO" --title "Ferry $VERSION" --notes-file RELEASE_NOTES \
  --target "$(git rev-parse HEAD)" "dist/Ferry-$VERSION.zip" dist/latest.json

echo "==> Checking what installed copies will see"
FEED="$(curl -fsSL "$(cat UPDATE_URL)")"
LIVE="$(printf '%s' "$FEED" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')"
[ "$LIVE" = "$VERSION" ] || { echo "The feed still says $LIVE (GitHub can take a minute). Re-check: curl -L $(cat UPDATE_URL)" >&2; exit 1; }
ZIPURL="$(printf '%s' "$FEED" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["url"])')"
WANT="$(printf '%s' "$FEED" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["sha256"])')"
GOT="$(curl -fsSL "$ZIPURL" | shasum -a 256 | cut -d' ' -f1)"
[ "$GOT" = "$WANT" ] || { echo "Downloaded zip doesn't match the feed's checksum!" >&2; exit 1; }
echo "==> Released Ferry $VERSION: feed and download verified."
