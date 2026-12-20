#!/bin/sh
# Install the official tvOS xcframework without committing binary slices.
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build
dir=.build/TVVLCKit-binary
sha=b5f90c226ed54d9dc1c03901c60dc7749b74a53caace2c3047e4c0b7a063e46c
if [ -d "$dir/TVVLCKit.xcframework" ] && [ "$(cat "$dir/.sha256" 2>/dev/null || :)" = "$sha" ]; then
    exit 0
fi
tmp=$(mktemp -d .build/vlc.XXXXXXXX)
trap 'rm -r "$tmp"' EXIT
curl --fail --location --retry 3 --output "$tmp/vlc.tar.xz" \
    https://download.videolan.org/pub/cocoapods/prod/TVVLCKit-3.7.3-319ed2c0-79128878.tar.xz
echo "$sha  $tmp/vlc.tar.xz" | shasum -a 256 --check
tar -xJf "$tmp/vlc.tar.xz" -C "$tmp" TVVLCKit-binary/TVVLCKit.xcframework TVVLCKit-binary/COPYING.txt
echo "$sha" > "$tmp/TVVLCKit-binary/.sha256"
if [ -d "$dir" ]; then mv "$dir" "$tmp/previous"; fi
mv "$tmp/TVVLCKit-binary" "$dir"
