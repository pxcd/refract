#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
revision=03272615ed20cd39fb73c3c5be71f8cf60b910f3
source="$root/build/relayvsr-source"

if [[ ! -d "$source/.git" ]]; then
    mkdir -p "$source"
    git -C "$source" init -q
fi
if ! git -C "$source" cat-file -e "$revision^{commit}" 2>/dev/null; then
    git -C "$source" fetch --depth 1 https://github.com/xocialize/mlx-relayvsr-swift.git "$revision"
fi
git -C "$source" checkout --detach "$revision" >&2
git -C "$source" diff --quiet "$revision"
patch="$root/scripts/relayvsr-progress.patch"
git -C "$source" apply "$patch"
trap 'git -C "$source" apply --reverse "$patch"' EXIT
cp scripts/relayvsr-Package.resolved "$source/Package.resolved"
xcrun --no-cache metal -v >&2
swift build --package-path "$source" --only-use-versions-from-resolved-file \
    -c release --build-system swiftbuild --product relayvsr-smoke >&2
cmp scripts/relayvsr-Package.resolved "$source/Package.resolved"

products="$source/.build/out/Products/Release"
destination="$1"
mkdir -p "$destination/Notices"
cp "$products/relayvsr-smoke" "$destination/"
cp -R "$products/mlx-swift_Cmlx.bundle" "$destination/"
cp "$source/LICENSE" "$destination/Notices/RelayVSR-LICENSE"
cp "$source/NOTICE" "$destination/Notices/RelayVSR-NOTICE"
for dependency in DesignScaffold frame-stream-native mlx-engine-swift mlx-swift; do
    cp "$source/.build/checkouts/$dependency/LICENSE" "$destination/Notices/$dependency-LICENSE"
done
cp "$source/.build/checkouts/swift-numerics/LICENSE.txt" "$destination/Notices/swift-numerics-LICENSE"
printf '%s\n' "$revision" > "$destination/source-revision.txt"
cp scripts/relayvsr-Package.resolved "$destination/Package.resolved"
/usr/bin/codesign --force --sign - "$destination/relayvsr-smoke"
