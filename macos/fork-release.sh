#!/bin/bash
# Builds the fork, then publishes a GitHub release on rhukster/tailremote with the app zip and the
# latest.json manifest that fork builds check (Updater.manifestURL).
# Usage: ./fork-release.sh "Release notes"   (bump CFBundleShortVersionString in Packaging/Info.plist first)
# Fork versions add a fourth number to the upstream version they're based on: 2.0.0.1, 2.0.0.2, ...
set -euo pipefail
export SDKROOT=${SDKROOT:-macosx}  # Xcode 27.3: plain xcrun resolves the Command Line Tools SDK path
cd "$(dirname "$0")"

repo=rhukster/tailremote
notes=${1:?"Usage: ./fork-release.sh \"Release notes\""}
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Packaging/Info.plist)
tag="v$version"
arch=$(uname -m)
[[ "$arch" == "arm64" ]] || { echo "Build on Apple Silicon (the manifest only lists macos-arm64)." >&2; exit 1; }
if gh release view "$tag" --repo "$repo" >/dev/null 2>&1; then
    echo "$tag already exists; bump the version in Packaging/Info.plist." >&2; exit 1
fi

./build.sh
app="$PWD/.build/TailRemote.app"
codesign --verify --deep --strict "$app"
team=$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')
[[ -n "$team" && "$team" != "not set" ]] || { echo "App isn't signed with a team; installed builds would reject it." >&2; exit 1; }

dist="$PWD/dist/fork-$version"
rm -rf "$dist" && mkdir -p "$dist"
zip="TailRemote-$version-$arch.zip"
ditto -c -k --norsrc --noextattr --keepParent "$app" "$dist/$zip"
sha=$(shasum -a 256 "$dist/$zip" | awk '{print $1}')
url="https://github.com/$repo/releases/download/$tag/$zip"

VERSION="$version" NOTES="$notes" URL="$url" SHA="$sha" python3 -c '
import json, os
print(json.dumps({"version": os.environ["VERSION"], "notes": os.environ["NOTES"],
    "platforms": {"macos-arm64": {"version": os.environ["VERSION"], "url": os.environ["URL"], "sha256": os.environ["SHA"]}}}, indent=2))
' > "$dist/latest.json"

gh release create "$tag" --repo "$repo" --target "$(git rev-parse HEAD)" --title "$version" --notes "$notes" \
    "$dist/$zip" "$dist/latest.json"
echo "Released $tag (team $team, sha256 $sha)"
